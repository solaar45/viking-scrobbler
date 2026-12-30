defmodule AppApiWeb.StatsController do
  use AppApiWeb, :controller
  alias AppApi.{Listen, Repo}
  import Ecto.Query

  # ═══════════════════════════════════════════════════════════════
  # OVERVIEW ENDPOINT
  # ═══════════════════════════════════════════════════════════════

  # GET /api/stats/overview
  def overview(conn, params) do
    range = params["range"] || "month"
    query = Listen |> apply_time_filter(params)

    total_plays = Repo.aggregate(query, :count, :id)

    unique_artists = Repo.one(from(l in query, where: not is_nil(l.artist_name) and l.artist_name != "", select: fragment("count(distinct ?)", l.artist_name))) || 0
    unique_albums = Repo.one(from(l in query, where: not is_nil(l.release_name) and l.release_name != "", select: fragment("count(distinct ?)", l.release_name))) || 0

    # Total listening time
    total_ms = Repo.one(from(l in query, select: sum(l.duration_ms))) || 0
    total_listening_time = format_duration(total_ms)

    # Top artist WITH sample_listen_id for cover
    top_artist =
      Repo.one(
        from(l in query,
          where: not is_nil(l.artist_name) and l.artist_name != "",
          group_by: l.artist_name,
          select: %{
            name: l.artist_name, 
            plays: count(l.id),
            sample_listen_id: max(l.id)
          },
          order_by: [desc: count(l.id)],
          limit: 1
        )
      ) || %{name: "N/A", plays: 0, sample_listen_id: nil}

    # Top track WITH sample_listen_id for cover
    top_track =
      Repo.one(
        from(l in query,
          where: not is_nil(l.track_name) and l.track_name != "",
          group_by: [l.track_name, l.artist_name],
          select: %{
            name: l.track_name, 
            artist: l.artist_name, 
            plays: count(l.id),
            sample_listen_id: max(l.id)
          },
          order_by: [desc: count(l.id)],
          limit: 1
        )
      ) || %{name: "N/A", artist: "N/A", plays: 0, sample_listen_id: nil}

    # Top album WITH sample_listen_id for cover
    top_album =
      Repo.one(
        from(l in query,
          where: not is_nil(l.release_name) and l.release_name != "",
          group_by: [l.release_name, l.artist_name],
          select: %{
            name: l.release_name, 
            artist: l.artist_name, 
            plays: count(l.id),
            sample_listen_id: max(l.id)
          },
          order_by: [desc: count(l.id)],
          limit: 1
        )
      ) || %{name: "N/A", artist: "N/A", plays: 0, sample_listen_id: nil}

    # Smart cover resolution for top items
    top_artist_cover =
      if top_artist.name != "N/A" do
        resolve_cover_id_for_artist(top_artist.name)
      end

    top_track_cover =
      if top_track.name != "N/A" do
        resolve_cover_id_for_track(top_track.name, top_track.artist)
      end

    top_album_cover =
      if top_album.name != "N/A" do
        resolve_cover_id_for_album(top_album.name, top_album.artist)
      end

    top_artist =
      top_artist
      |> Map.put(:additional_info, %{navidrome_id: top_artist_cover})
      |> Map.delete(:sample_listen_id)

    top_track =
      top_track
      |> Map.put(:additional_info, %{navidrome_id: top_track_cover})
      |> Map.delete(:sample_listen_id)

    top_album =
      top_album
      |> Map.put(:additional_info, %{navidrome_id: top_album_cover})
      |> Map.delete(:sample_listen_id)

    # Recent activity with zero-filling and adaptive range
    recent_activity = generate_activity(query, range)

    # ── BREAKDOWN BY PLAYER ──────────────────────────────────────
    player_query =
      from(l in query,
        group_by: fragment("COALESCE(NULLIF(json_extract(?, '$.media_player'), ''), NULLIF(?, ''), 'Unknown Client')", l.additional_info, l.music_service),
        select: %{
          name: fragment("COALESCE(NULLIF(json_extract(?, '$.media_player'), ''), NULLIF(?, ''), 'Unknown Client')", l.additional_info, l.music_service),
          plays: count(l.id)
        },
        order_by: [desc: count(l.id)]
      )

    player_stats = Repo.all(player_query)
    total_player_plays = Enum.sum(Enum.map(player_stats, & &1.plays))

    breakdown_by_player =
      Enum.map(player_stats, fn p ->
        share =
          if total_player_plays > 0 do
            "#{Float.round(p.plays / total_player_plays * 100, 1)}%"
          else
            "0.0%"
          end

        %{name: p.name, plays: p.plays, share: share}
      end)

    # ── BREAKDOWN BY HOUR (Morning / Afternoon / Evening / Night) ─
    hour_buckets = [
      {"Morning (6-12)", 6, 11},
      {"Afternoon (12-18)", 12, 17},
      {"Evening (18-24)", 18, 23},
      {"Night (0-6)", 0, 5}
    ]

    hour_query =
      from(l in query,
        where: not is_nil(l.listened_at),
        group_by: fragment("CAST(strftime('%H', datetime(?, 'unixepoch')) AS INTEGER)", l.listened_at),
        select: %{
          hour: fragment("CAST(strftime('%H', datetime(?, 'unixepoch')) AS INTEGER)", l.listened_at),
          plays: count(l.id)
        }
      )

    hour_counts =
      Repo.all(hour_query)
      |> Enum.map(fn %{hour: h, plays: p} -> {h, p} end)
      |> Map.new()

    total_hour_plays = Enum.sum(Map.values(hour_counts))

    breakdown_by_hour =
      Enum.map(hour_buckets, fn {label, min_h, max_h} ->
        plays =
          Enum.reduce(min_h..max_h, 0, fn h, acc ->
            acc + Map.get(hour_counts, h, 0)
          end)

        share =
          if total_hour_plays > 0 do
            "#{Float.round(plays / total_hour_plays * 100, 1)}%"
          else
            "0.0%"
          end

        %{name: label, plays: plays, share: share}
      end)

    # ── BREAKDOWN BY GENRE ───────────────────────────────────────
    genre_query =
      from(l in query,
        where: not is_nil(l.metadata) or not is_nil(l.additional_info),
        select: %{metadata: l.metadata, additional_info: l.additional_info}
      )

    genres_list =
      Repo.all(genre_query)
      |> Enum.flat_map(fn l ->
        meta = parse_metadata(l.metadata)
        info = parse_metadata(l.additional_info)

        raw =
          meta["genres"] ||
          meta["genre"] ||
          info["genres"] ||
          info["genre"] ||
          []

        case raw do
          list when is_list(list) -> list
          str when is_binary(str) and str != "" -> String.split(str, ~r/[,;]\s*/)
          _ -> []
        end
      end)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 in ["", nil, "–", "Unknown"]))

    genre_counts = Enum.frequencies(genres_list)
    total_genre_plays = Enum.sum(Map.values(genre_counts))

    breakdown_by_genre =
      if total_genre_plays > 0 do
        genre_counts
        |> Enum.sort_by(fn {_genre, count} -> count end, :desc)
        |> Enum.take(6)
        |> Enum.map(fn {genre, plays} ->
          share = "#{Float.round(plays / total_genre_plays * 100, 1)}%"
          %{name: genre, plays: plays, share: share}
        end)
      else
        []
      end

    json(conn, %{
      total_plays: total_plays,
      unique_artists: unique_artists,
      unique_albums: unique_albums,
      total_listening_time: total_listening_time,
      top_artist: top_artist,
      top_track: top_track,
      top_album: top_album,
      recent_activity: recent_activity,
      breakdown_by_player: breakdown_by_player,
      breakdown_by_hour: breakdown_by_hour,
      breakdown_by_genre: breakdown_by_genre
    })
  end

  # ═══════════════════════════════════════════════════════════════
  # TOP ARTISTS
  # ═══════════════════════════════════════════════════════════════

  # GET /api/stats/top-artists
  def top_artists(conn, params) do
    limit = String.to_integer(params["limit"] || "50")
    range = params["range"] || "month"

    query = Listen |> apply_time_filter(params)
    total_plays = Repo.aggregate(query, :count, :id)

    stats_query =
      query
      |> where([l], not is_nil(l.artist_name) and l.artist_name != "")
      |> group_by([l], l.artist_name)
      |> select([l], %{
        name: l.artist_name,
        plays: count(l.id),
        last_played: max(l.listened_at),
        avg_per_day: fragment("ROUND(COUNT(*) * 1.0 / ?, 1)", ^get_days_for_range(range)),
        sample_listen_id: fragment(
          "COALESCE(MAX(CASE WHEN (json_extract(?, '$.navidrome_id') IS NOT NULL AND json_extract(?, '$.navidrome_id') != '') OR (json_extract(?, '$.coverArt') IS NOT NULL AND json_extract(?, '$.coverArt') != '') THEN ? END), MAX(?))",
          l.metadata, l.metadata, l.metadata, l.metadata, l.id, l.id
        )
      })
      |> order_by([l], desc: count(l.id))
      |> limit(^limit)

    artists = Repo.all(stats_query)

    # Get ALL listens for these artists to calculate unique_tracks
    artist_names = Enum.map(artists, & &1.name)

    tracks_by_artist =
      if length(artist_names) > 0 do
        Repo.all(
          from(l in query,
            where: l.artist_name in ^artist_names,
            select: %{artist: l.artist_name, track: l.track_name}
          )
        )
        |> Enum.group_by(& &1.artist, & &1.track)
        |> Enum.map(fn {artist, tracks} -> {artist, Enum.uniq(tracks) |> length()} end)
        |> Map.new()
      else
        %{}
      end

    # Get navidrome_id from sample listen for each artist
    sample_listen_ids = Enum.map(artists, & &1.sample_listen_id)
    navidrome_ids = get_navidrome_ids_batch(sample_listen_ids)

    stats =
      artists
      |> Enum.with_index(1)
      |> Enum.map(fn {artist, rank} ->
        unique_tracks = Map.get(tracks_by_artist, artist.name, 0)

        percentage =
          if total_plays > 0 do
            Float.round(artist.plays / total_plays * 100, 1)
          else
            0.0
          end

        navidrome_id =
          Map.get(navidrome_ids, artist.sample_listen_id) ||
          resolve_cover_id_for_artist(artist.name)

        artist
        |> Map.put(:rank, rank)
        |> Map.put(:percentage, percentage)
        |> Map.put(:unique_tracks, unique_tracks)
        |> Map.put(:last_played_relative, format_relative_time(artist.last_played))
        |> Map.put(:navidrome_id, navidrome_id)
        |> Map.delete(:sample_listen_id)
      end)

    json(conn, %{
      data: stats,
      meta: %{
        range: range,
        limit: limit,
        total: length(stats),
        generated_at: DateTime.utc_now() |> DateTime.to_iso8601()
      }
    })
  end

  # ═══════════════════════════════════════════════════════════════
  # TOP TRACKS
  # ═══════════════════════════════════════════════════════════════

  # GET /api/stats/top-tracks
  def top_tracks(conn, params) do
    limit = String.to_integer(params["limit"] || "50")
    range = params["range"] || "month"

    query = Listen |> apply_time_filter(params)
    total_plays = Repo.aggregate(query, :count, :id)

    stats_query =
      query
      |> where([l], not is_nil(l.track_name) and l.track_name != "")
      |> group_by([l], [l.track_name, l.artist_name, l.release_name])
      |> select([l], %{
        track: l.track_name,
        artist: l.artist_name,
        album: l.release_name,
        plays: count(l.id),
        last_played: max(l.listened_at),
        sample_listen_id: fragment(
          "COALESCE(MAX(CASE WHEN (json_extract(?, '$.navidrome_id') IS NOT NULL AND json_extract(?, '$.navidrome_id') != '') OR (json_extract(?, '$.coverArt') IS NOT NULL AND json_extract(?, '$.coverArt') != '') THEN ? END), MAX(?))",
          l.metadata, l.metadata, l.metadata, l.metadata, l.id, l.id
        )
      })
      |> order_by([l], desc: count(l.id))
      |> limit(^limit)

    tracks = Repo.all(stats_query)

    # Get navidrome_id from sample listen for each track
    sample_listen_ids = Enum.map(tracks, & &1.sample_listen_id)
    navidrome_ids = get_navidrome_ids_batch(sample_listen_ids)

    stats =
      tracks
      |> Enum.with_index(1)
      |> Enum.map(fn {stat, rank} ->
        percentage =
          if total_plays > 0 do
            Float.round(stat.plays / total_plays * 100, 1)
          else
            0.0
          end

        navidrome_id =
          Map.get(navidrome_ids, stat.sample_listen_id) ||
          resolve_cover_id_for_track(stat.track, stat.artist)

        stat
        |> Map.put(:rank, rank)
        |> Map.put(:percentage, percentage)
        |> Map.put(:last_played_relative, format_relative_time(stat.last_played))
        |> Map.put(:navidrome_id, navidrome_id)
        |> Map.delete(:sample_listen_id)
      end)

    json(conn, %{data: stats, meta: get_meta_info(params)})
  end

  # ═══════════════════════════════════════════════════════════════
  # TOP ALBUMS
  # ═══════════════════════════════════════════════════════════════

  # GET /api/stats/top-albums
  def top_albums(conn, params) do
    limit = String.to_integer(params["limit"] || "50")
    range = params["range"] || "month"

    query = Listen |> apply_time_filter(params)
    total_plays = Repo.aggregate(query, :count, :id)

    stats_query =
      query
      |> where([l], not is_nil(l.release_name) and l.release_name != "")
      |> group_by([l], [l.release_name, l.artist_name])
      |> select([l], %{
        album: l.release_name,
        artist: l.artist_name,
        plays: count(l.id),
        last_played: max(l.listened_at),
        sample_listen_id: fragment(
          "COALESCE(MAX(CASE WHEN (json_extract(?, '$.navidrome_id') IS NOT NULL AND json_extract(?, '$.navidrome_id') != '') OR (json_extract(?, '$.coverArt') IS NOT NULL AND json_extract(?, '$.coverArt') != '') THEN ? END), MAX(?))",
          l.metadata, l.metadata, l.metadata, l.metadata, l.id, l.id
        )
      })
      |> order_by([l], desc: count(l.id))
      |> limit(^limit)

    albums = Repo.all(stats_query)

    # Get navidrome_id from sample listen for each album
    sample_listen_ids = Enum.map(albums, & &1.sample_listen_id)
    navidrome_ids = get_navidrome_ids_batch(sample_listen_ids)

    stats =
      albums
      |> Enum.with_index(1)
      |> Enum.map(fn {stat, rank} ->
        percentage =
          if total_plays > 0 do
            Float.round(stat.plays / total_plays * 100, 1)
          else
            0.0
          end

        navidrome_id =
          Map.get(navidrome_ids, stat.sample_listen_id) ||
          resolve_cover_id_for_album(stat.album, stat.artist)

        stat
        |> Map.put(:rank, rank)
        |> Map.put(:percentage, percentage)
        |> Map.put(:completion_rate, 85)
        |> Map.put(:last_played_relative, format_relative_time(stat.last_played))
        |> Map.put(:navidrome_id, navidrome_id)
        |> Map.delete(:sample_listen_id)
      end)

    json(conn, %{data: stats, meta: get_meta_info(params)})
  end

  # ═══════════════════════════════════════════════════════════════
  # TOP GENRES
  # ═══════════════════════════════════════════════════════════════

  # GET /api/stats/top-genres
  def top_genres(conn, params) do
    limit = String.to_integer(params["limit"] || "50")
    range = params["range"] || "month"

    query =
      Listen
      |> apply_time_filter(params)
      |> where([l], not is_nil(l.metadata))
      |> select([l], %{
        metadata: l.metadata,
        duration_ms: l.duration_ms,
        listened_at: l.listened_at
      })

    listens = Repo.all(query)

    # Parse genres from JSON metadata
    genre_stats =
      listens
      |> Enum.flat_map(fn listen ->
        metadata = parse_metadata(listen.metadata)

        raw_genres =
          case metadata do
            %{"genres" => genres} when is_list(genres) ->
              genres

            %{"genres" => genres} when is_binary(genres) and genres != "" ->
              String.split(genres, ~r/[,;]\s*/)

            %{"genre" => genre} when is_list(genre) ->
              genre

            %{"genre" => genre} when is_binary(genre) and genre != "" ->
              String.split(genre, ~r/[,;]\s*/)

            _ ->
              []
          end
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 in ["", "-"]))

        Enum.map(raw_genres, &{&1, listen.duration_ms || 0, listen.listened_at})
      end)
      |> Enum.group_by(
        fn {genre, _, _} -> genre end,
        fn {_, duration, listened_at} -> {duration, listened_at} end
      )
      |> Enum.map(fn {genre, data} ->
        durations = Enum.map(data, fn {d, _} -> d end)
        listen_times = Enum.map(data, fn {_, ts} -> ts end)

        %{
          genre: genre,
          plays: length(data),
          avg_duration: avg_duration(durations),
          artists: 0,
          last_played: Enum.max(listen_times)
        }
      end)
      |> Enum.sort_by(& &1.plays, :desc)
      |> Enum.take(limit)
      |> Enum.with_index(1)
      |> Enum.map(fn {stat, rank} ->
        stat
        |> Map.put(:rank, rank)
        |> Map.put(:last_played_relative, format_relative_time(stat.last_played))
      end)

    total_plays = Enum.sum(Enum.map(genre_stats, & &1.plays))

    genre_stats =
      Enum.map(genre_stats, fn stat ->
        percentage =
          if total_plays > 0 do
            Float.round(stat.plays / total_plays * 100, 1)
          else
            0.0
          end

        Map.put(stat, :percentage, percentage)
      end)

    json(conn, %{data: genre_stats, meta: get_meta_info(params)})
  end

  # ═══════════════════════════════════════════════════════════════
  # TOP YEARS
  # ═══════════════════════════════════════════════════════════════

  # GET /api/stats/top-years
  def top_years(conn, params) do
    limit = String.to_integer(params["limit"] || "50")
    range = params["range"] || "month"

    query =
      Listen
      |> apply_time_filter(params)
      |> where([l], not is_nil(l.metadata))
      |> select([l], %{
        metadata: l.metadata,
        release_name: l.release_name,
        artist_name: l.artist_name,
        listened_at: l.listened_at
      })

    listens = Repo.all(query)

    year_stats =
      listens
      |> Enum.map(fn listen ->
        metadata = parse_metadata(listen.metadata)
        year = extract_year(metadata)
        {year, listen.release_name, listen.artist_name, listen.listened_at}
      end)
      |> Enum.filter(fn {year, _, _, _} -> is_integer(year) and year > 1000 end)
      |> Enum.group_by(fn {year, _, _, _} -> year end)
      |> Enum.map(fn {year, items} ->
        albums =
          items
          |> Enum.map(fn {_, album, _, _} -> album end)
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()

        listen_times = items |> Enum.map(fn {_, _, _, ts} -> ts end)

        top_album_data =
          items
          |> Enum.frequencies_by(fn {_, album, artist, _} -> {album, artist} end)
          |> Enum.max_by(fn {_, count} -> count end, fn -> {{nil, nil}, 0} end)
          |> elem(0)

        top_album_label =
          case top_album_data do
            {album_name, artist_name} when is_binary(album_name) and is_binary(artist_name) ->
              "#{album_name} - #{artist_name}"

            {album_name, _} when is_binary(album_name) ->
              album_name

            _ ->
              "Unknown"
          end

        %{
          year: year,
          plays: length(items),
          albums: length(albums),
          top_album: top_album_label,
          last_played: Enum.max(listen_times)
        }
      end)
      |> Enum.sort_by(& &1.plays, :desc)
      |> Enum.take(limit)
      |> Enum.with_index(1)
      |> Enum.map(fn {stat, rank} ->
        stat
        |> Map.put(:rank, rank)
        |> Map.put(:last_played_relative, format_relative_time(stat.last_played))
      end)

    total_plays = Enum.sum(Enum.map(year_stats, & &1.plays))

    year_stats =
      Enum.map(year_stats, fn stat ->
        percentage =
          if total_plays > 0 do
            Float.round(stat.plays / total_plays * 100, 1)
          else
            0.0
          end

        Map.put(stat, :percentage, percentage)
      end)

    json(conn, %{data: year_stats, meta: get_meta_info(params)})
  end

  # ═══════════════════════════════════════════════════════════════
  # TOP DATES
  # ═══════════════════════════════════════════════════════════════

  # GET /api/stats/top-dates
  def top_dates(conn, params) do
    limit = String.to_integer(params["limit"] || "50")
    range = params["range"] || "month"

    query = Listen |> apply_time_filter(params)
    total_plays = Repo.aggregate(query, :count, :id)

    stats_query =
      query
      |> group_by([l], fragment("DATE(datetime(?, 'unixepoch'))", l.listened_at))
      |> select([l], %{
        date: fragment("DATE(datetime(?, 'unixepoch'))", l.listened_at),
        day: fragment("strftime('%w', datetime(?, 'unixepoch'))", l.listened_at),
        plays: count(l.id)
      })
      |> order_by([l], desc: count(l.id))
      |> limit(^limit)

    stats =
      Repo.all(stats_query)
      |> Enum.with_index(1)
      |> Enum.map(fn {stat, rank} ->
        percentage =
          if total_plays > 0 do
            Float.round(stat.plays / total_plays * 100, 1)
          else
            0.0
          end

        stat
        |> Map.put(:rank, rank)
        |> Map.put(:percentage, percentage)
        |> Map.put(:day_name, day_name(stat.day))
      end)

    json(conn, %{data: stats, meta: get_meta_info(params)})
  end

  # ═══════════════════════════════════════════════════════════════
  # TOP TIMES
  # ═══════════════════════════════════════════════════════════════

  # GET /api/stats/top-times
  def top_times(conn, params) do
    range = params["range"] || "month"

    query = Listen |> apply_time_filter(params)
    total_plays = Repo.aggregate(query, :count, :id)

    days_divisor = get_days_for_range(params)

    stats_query =
      query
      |> group_by([l], fragment("strftime('%H', datetime(?, 'unixepoch'))", l.listened_at))
      |> select([l], %{
        hour:
          fragment("CAST(strftime('%H', datetime(?, 'unixepoch')) AS INTEGER)", l.listened_at),
        plays: count(l.id)
      })
      |> order_by([l], desc: count(l.id))
      |> limit(24)

    stats =
      Repo.all(stats_query)
      |> Enum.with_index(1)
      |> Enum.map(fn {stat, rank} ->
        percentage =
          if total_plays > 0 do
            Float.round(stat.plays / total_plays * 100, 1)
          else
            0.0
          end

        avg_per_day = Float.round(stat.plays / max(days_divisor, 1), 1)

        stat
        |> Map.put(:rank, rank)
        |> Map.put(:percentage, percentage)
        |> Map.put(:avg_per_day, avg_per_day)
        |> Map.put(
          :hour_range,
          "#{String.pad_leading(to_string(stat.hour), 2, "0")}:00-#{String.pad_leading(to_string(rem(stat.hour + 1, 24)), 2, "0")}:00"
        )
      end)

    json(conn, %{data: stats, meta: get_meta_info(params)})
  end

  # ═══════════════════════════════════════════════════════════════
  # TOP DURATIONS
  # ═══════════════════════════════════════════════════════════════

  # GET /api/stats/top-durations
  def top_durations(conn, params) do
    range = params["range"] || "month"

    query =
      Listen
      |> apply_time_filter(params)
      |> where([l], not is_nil(l.duration_ms))
      |> select([l], %{duration_ms: l.duration_ms})

    listens = Repo.all(query)

    duration_ranges = [
      {"<1 min", 0, 60_000},
      {"1-2 min", 60_000, 120_000},
      {"2-3 min", 120_000, 180_000},
      {"3-4 min", 180_000, 240_000},
      {"4-6 min", 240_000, 360_000},
      {"6-8 min", 360_000, 480_000},
      {"8-10 min", 480_000, 600_000},
      {"10-12 min", 600_000, 720_000},
      {"12-15 min", 720_000, 900_000},
      {"15+ min", 900_000, 999_999_999}
    ]

    duration_stats =
      duration_ranges
      |> Enum.map(fn {label, min_ms, max_ms} ->
        filtered =
          Enum.filter(listens, fn l ->
            l.duration_ms >= min_ms && l.duration_ms < max_ms
          end)

        plays = length(filtered)
        total_time_ms = Enum.sum(Enum.map(filtered, & &1.duration_ms))

        %{
          duration_range: label,
          plays: plays,
          tracks: plays,
          total_time: format_duration(total_time_ms)
        }
      end)
      |> Enum.filter(&(&1.plays > 0))
      |> Enum.sort_by(& &1.plays, :desc)
      |> Enum.with_index(1)
      |> Enum.map(fn {stat, rank} -> Map.put(stat, :rank, rank) end)

    total_plays = Enum.sum(Enum.map(duration_stats, & &1.plays))

    duration_stats =
      Enum.map(duration_stats, fn stat ->
        percentage =
          if total_plays > 0 do
            Float.round(stat.plays / total_plays * 100, 1)
          else
            0.0
          end

        Map.put(stat, :percentage, percentage)
      end)

    json(conn, %{data: duration_stats, meta: get_meta_info(params)})
  end

  # ═══════════════════════════════════════════════════════════════
  # TOP QUALITY / FORMATS
  # ═══════════════════════════════════════════════════════════════

  @lossless_codecs ~w(flac alac ape wavpack wv tta wav aiff aif pcm dsd dsf dff)

  # GET /api/stats/top-quality
  def top_quality(conn, params) do
    limit =
      case Integer.parse(to_string(params["limit"] || "50")) do
        {n, _} -> n |> max(1) |> min(500)
        :error -> 50
      end

    listens =
      Listen
      |> apply_time_filter(params)
      |> select([l], %{
        metadata: l.metadata,
        additional_info: l.additional_info
      })
      |> Repo.all()

    parsed =
      Enum.map(listens, fn l ->
        meta = parse_metadata_map(l.metadata)
        info = if is_map(l.additional_info), do: l.additional_info, else: %{}

        raw_codec =
          info["originalCodec"] || meta["codec"] || info["originalFormat"] || meta["format"]

        codec =
          if is_binary(raw_codec) and String.trim(raw_codec) != "" do
            raw_codec |> String.trim() |> String.downcase()
          else
            nil
          end

        sampling_rate = parse_positive_int(info["originalSamplingRate"] || meta["samplingRate"])
        bit_depth = parse_positive_int(info["originalBitDepth"] || meta["bitDepth"])
        bitrate = parse_positive_int(info["originalBitRate"] || meta["bitrate"])
        is_lossless = codec != nil and codec in @lossless_codecs
        is_hi_res = is_lossless and ((bit_depth || 0) > 16 or (sampling_rate || 0) > 48_000)

        %{
          codec: codec,
          sampling_rate: sampling_rate,
          bit_depth: bit_depth,
          bitrate: bitrate,
          is_lossless: is_lossless,
          is_hi_res: is_hi_res
        }
      end)

    tracked = Enum.filter(parsed, fn item -> not is_nil(item.codec) end)
    unknown_plays = length(parsed) - length(tracked)
    tracked_plays = length(tracked)

    lossless_plays = Enum.count(tracked, & &1.is_lossless)
    hi_res_plays = Enum.count(tracked, & &1.is_hi_res)
    lossy_plays = tracked_plays - lossless_plays

    all_bitrates = tracked |> Enum.map(& &1.bitrate) |> Enum.reject(&is_nil/1)

    overall_avg_bitrate =
      if all_bitrates != [] do
        round(Enum.sum(all_bitrates) / length(all_bitrates))
      else
        nil
      end

    stats =
      tracked
      |> Enum.group_by(fn item ->
        if item.is_lossless do
          {item.codec, item.sampling_rate, item.bit_depth}
        else
          {item.codec, nil, nil}
        end
      end)
      |> Enum.map(fn {{codec, sr, bd}, items} ->
        plays = length(items)
        is_lossless = codec in @lossless_codecs
        is_hi_res = is_lossless and ((bd || 0) > 16 or (sr || 0) > 48_000)

        bitrates = items |> Enum.map(& &1.bitrate) |> Enum.reject(&is_nil/1)

        avg_bitrate =
          if bitrates != [] do
            round(Enum.sum(bitrates) / length(bitrates))
          else
            nil
          end

        percentage =
          if tracked_plays > 0 do
            Float.round(plays / tracked_plays * 100, 1)
          else
            0.0
          end

        tier =
          cond do
            is_hi_res -> "Hi-Res"
            is_lossless -> "Lossless"
            true -> "Lossy"
          end

        %{
          quality_label: format_quality_label(codec, is_lossless, sr, bd),
          codec: codec,
          tier: tier,
          is_lossless: is_lossless,
          sampling_rate: sr,
          bit_depth: bd,
          avg_bitrate: avg_bitrate,
          plays: plays,
          percentage: percentage
        }
      end)
      |> Enum.sort_by(& &1.plays, :desc)
      |> Enum.take(limit)
      |> Enum.with_index(1)
      |> Enum.map(fn {stat, rank} -> Map.put(stat, :rank, rank) end)

    summary = %{
      tracked_plays: tracked_plays,
      unknown_plays: unknown_plays,
      lossless_plays: lossless_plays,
      hi_res_plays: hi_res_plays,
      lossy_plays: lossy_plays,
      lossless_percentage: if(tracked_plays > 0, do: Float.round(lossless_plays / tracked_plays * 100, 1), else: 0.0),
      hi_res_percentage: if(tracked_plays > 0, do: Float.round(hi_res_plays / tracked_plays * 100, 1), else: 0.0),
      lossy_percentage: if(tracked_plays > 0, do: Float.round(lossy_plays / tracked_plays * 100, 1), else: 0.0),
      avg_bitrate: overall_avg_bitrate
    }

    json(conn, %{data: stats, summary: summary, meta: get_meta_info(params)})
  end

  defp parse_metadata_map(nil), do: %{}
  defp parse_metadata_map(""), do: %{}
  defp parse_metadata_map(map) when is_map(map), do: map
  defp parse_metadata_map(str) when is_binary(str) do
    case Jason.decode(str) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end
  defp parse_metadata_map(_), do: %{}

  defp parse_positive_int(val) when is_integer(val) and val > 0, do: val
  defp parse_positive_int(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, _} when n > 0 -> n
      _ -> nil
    end
  end
  defp parse_positive_int(_), do: nil

  defp format_sample_rate_khz(sr) when is_integer(sr) and sr > 0 do
    khz = sr / 1000

    if khz == Float.floor(khz) do
      Integer.to_string(trunc(khz))
    else
      :erlang.float_to_binary(khz, decimals: 1)
    end
  end
  defp format_sample_rate_khz(_), do: nil

  defp format_quality_label(codec, true, sr, bd) when not is_nil(sr) and not is_nil(bd) do
    "#{String.upcase(codec)} #{format_sample_rate_khz(sr)}/#{bd}"
  end
  defp format_quality_label(codec, true, sr, _bd) when not is_nil(sr) do
    "#{String.upcase(codec)} #{format_sample_rate_khz(sr)}kHz"
  end
  defp format_quality_label(codec, _is_lossless, _sr, _bd) do
    String.upcase(codec)
  end

  # ═══════════════════════════════════════════════════════════════
  # HELPER FUNCTIONS
  # ═══════════════════════════════════════════════════════════════

  defp apply_time_filter(query, %{"range" => "custom", "from" => from_param, "to" => to_param}) do
    query
    |> maybe_filter_from(from_param)
    |> maybe_filter_to(to_param)
  end

  defp apply_time_filter(query, %{"range" => "custom"} = params) do
    query
    |> maybe_filter_from(params["from"])
    |> maybe_filter_to(params["to"])
  end

  defp apply_time_filter(query, %{"range" => range}), do: apply_time_filter(query, range)

  defp apply_time_filter(query, "week") do
    ts = DateTime.utc_now() |> DateTime.add(-7, :day) |> DateTime.to_unix()
    where(query, [l], l.listened_at >= ^ts)
  end

  defp apply_time_filter(query, "month") do
    ts = DateTime.utc_now() |> DateTime.add(-30, :day) |> DateTime.to_unix()
    where(query, [l], l.listened_at >= ^ts)
  end

  defp apply_time_filter(query, "year") do
    ts = DateTime.utc_now() |> DateTime.add(-365, :day) |> DateTime.to_unix()
    where(query, [l], l.listened_at >= ^ts)
  end

  defp apply_time_filter(query, "all_time"), do: query
  defp apply_time_filter(query, _), do: query

  defp maybe_filter_from(query, nil), do: query
  defp maybe_filter_from(query, ""), do: query
  defp maybe_filter_from(query, from_val) do
    ts = parse_boundary_timestamp(from_val, :start_of_day)
    if ts, do: where(query, [l], l.listened_at >= ^ts), else: query
  end

  defp maybe_filter_to(query, nil), do: query
  defp maybe_filter_to(query, ""), do: query
  defp maybe_filter_to(query, to_val) do
    ts = parse_boundary_timestamp(to_val, :end_of_day)
    if ts, do: where(query, [l], l.listened_at <= ^ts), else: query
  end

  defp parse_boundary_timestamp(val, boundary) when is_binary(val) do
    case Integer.parse(val) do
      {ts, ""} ->
        ts
      _ ->
        case Date.from_iso8601(val) do
          {:ok, date} ->
            time = if boundary == :start_of_day, do: ~T[00:00:00], else: ~T[23:59:59]
            {:ok, dt} = DateTime.new(date, time, "Etc/UTC")
            DateTime.to_unix(dt)
          _ ->
            case DateTime.from_iso8601(val) do
              {:ok, dt, _} -> DateTime.to_unix(dt)
              _ -> nil
            end
        end
    end
  end
  defp parse_boundary_timestamp(val, _) when is_integer(val), do: val
  defp parse_boundary_timestamp(_, _), do: nil

  defp get_days_for_range(%{"range" => "custom", "from" => from_val, "to" => to_val}) do
    from_ts = parse_boundary_timestamp(from_val, :start_of_day) || 0
    to_ts = parse_boundary_timestamp(to_val, :end_of_day) || DateTime.to_unix(DateTime.utc_now())
    max(div(to_ts - from_ts, 86400), 1)
  end
  defp get_days_for_range(%{"range" => range}), do: get_days_for_range(range)
  defp get_days_for_range("week"), do: 7
  defp get_days_for_range("month"), do: 30
  defp get_days_for_range("year"), do: 365
  defp get_days_for_range("all_time"), do: 365
  defp get_days_for_range(_), do: 365

  defp get_meta_info(params) do
    %{
      range: params["range"] || "month",
      limit: String.to_integer(params["limit"] || "50"),
      generated_at: DateTime.utc_now() |> DateTime.to_iso8601()
    }
  end

  defp format_relative_time(unix_ts) do
    now = DateTime.utc_now() |> DateTime.to_unix()
    diff = now - unix_ts

    cond do
      diff < 3600 -> "#{div(diff, 60)}m ago"
      diff < 86400 -> "#{div(diff, 3600)}h ago"
      diff < 172_800 -> "Yesterday"
      true -> "#{div(diff, 86400)}d ago"
    end
  end

  defp format_duration(%Decimal{} = d), do: format_duration(d |> Decimal.round() |> Decimal.to_integer())
  defp format_duration(ms) when is_float(ms), do: format_duration(round(ms))

  defp format_duration(ms) when is_integer(ms) and ms > 0 do
    hours = div(ms, 3_600_000)
    minutes = div(rem(ms, 3_600_000), 60_000)
    "#{hours}h #{minutes}m"
  end

  defp format_duration(_), do: "0h 0m"

  defp avg_duration(durations) do
    valid_durations = Enum.filter(durations, fn d -> d != nil && d > 0 end)

    if length(valid_durations) > 0 do
      avg_ms = Enum.sum(valid_durations) / length(valid_durations)
      seconds = round(avg_ms / 1000)
      "#{div(seconds, 60)}:#{String.pad_leading(to_string(rem(seconds, 60)), 2, "0")}"
    else
      "N/A"
    end
  end

  defp day_name("0"), do: "Sun"
  defp day_name("1"), do: "Mon"
  defp day_name("2"), do: "Tue"
  defp day_name("3"), do: "Wed"
  defp day_name("4"), do: "Thu"
  defp day_name("5"), do: "Fri"
  defp day_name("6"), do: "Sat"
  defp day_name(_), do: "N/A"

  defp generate_activity(query, range) do
    today = Date.utc_today()

    case range do
      "week" ->
        start_date = Date.add(today, -6)
        dates = Enum.map(0..6, fn i -> Date.add(start_date, i) |> Date.to_iso8601() end)

        counts =
          Repo.all(
            from(l in query,
              where: not is_nil(l.listened_at),
              group_by: fragment("DATE(datetime(?, 'unixepoch'))", l.listened_at),
              select: %{
                date: fragment("DATE(datetime(?, 'unixepoch'))", l.listened_at),
                plays: count(l.id)
              }
            )
          )
          |> Enum.map(&{&1.date, &1.plays})
          |> Map.new()

        Enum.map(dates, fn d -> %{date: d, plays: Map.get(counts, d, 0)} end)

      "month" ->
        start_date = Date.add(today, -29)
        dates = Enum.map(0..29, fn i -> Date.add(start_date, i) |> Date.to_iso8601() end)

        counts =
          Repo.all(
            from(l in query,
              where: not is_nil(l.listened_at),
              group_by: fragment("DATE(datetime(?, 'unixepoch'))", l.listened_at),
              select: %{
                date: fragment("DATE(datetime(?, 'unixepoch'))", l.listened_at),
                plays: count(l.id)
              }
            )
          )
          |> Enum.map(&{&1.date, &1.plays})
          |> Map.new()

        Enum.map(dates, fn d -> %{date: d, plays: Map.get(counts, d, 0)} end)

      "year" ->
        current_year = today.year
        current_month = today.month

        months =
          Enum.map(11..0, fn offset ->
            m = current_month - offset
            {y, m} = if m <= 0, do: {current_year - 1, m + 12}, else: {current_year, m}
            "#{y}-#{String.pad_leading(to_string(m), 2, "0")}"
          end)

        counts =
          Repo.all(
            from(l in query,
              where: not is_nil(l.listened_at),
              group_by: fragment("strftime('%Y-%m', datetime(?, 'unixepoch'))", l.listened_at),
              select: %{
                date: fragment("strftime('%Y-%m', datetime(?, 'unixepoch'))", l.listened_at),
                plays: count(l.id)
              }
            )
          )
          |> Enum.map(&{&1.date, &1.plays})
          |> Map.new()

        Enum.map(months, fn m -> %{date: m, plays: Map.get(counts, m, 0)} end)

      "all_time" ->
        earliest_ts = Repo.one(from(l in query, where: not is_nil(l.listened_at), select: min(l.listened_at)))

        case earliest_ts && DateTime.from_unix(earliest_ts) do
          {:ok, earliest_dt} ->
            earliest_date = DateTime.to_date(earliest_dt)

            if Date.diff(today, earliest_date) > 45 do
              raw_months =
                Repo.all(
                  from(l in query,
                    where: not is_nil(l.listened_at),
                    group_by: fragment("strftime('%Y-%m', datetime(?, 'unixepoch'))", l.listened_at),
                    select: %{
                      date: fragment("strftime('%Y-%m', datetime(?, 'unixepoch'))", l.listened_at),
                      plays: count(l.id)
                    },
                    order_by: [asc: fragment("strftime('%Y-%m', datetime(?, 'unixepoch'))", l.listened_at)]
                  )
                )

              counts = Enum.map(raw_months, &{&1.date, &1.plays}) |> Map.new()
              first_m = (List.first(raw_months) || %{date: "#{today.year}-#{String.pad_leading(to_string(today.month), 2, "0")}"}).date
              [start_y, start_m] = String.split(first_m, "-") |> Enum.map(&String.to_integer/1)

              total_months = max((today.year - start_y) * 12 + (today.month - start_m), 0)

              all_months =
                Enum.map(0..total_months, fn offset ->
                  m_total = start_m + offset
                  y = start_y + div(m_total - 1, 12)
                  m = rem(m_total - 1, 12) + 1
                  "#{y}-#{String.pad_leading(to_string(m), 2, "0")}"
                end)

              Enum.map(all_months, fn m -> %{date: m, plays: Map.get(counts, m, 0)} end)
            else
              start_date = Date.add(today, -29)
              dates = Enum.map(0..29, fn i -> Date.add(start_date, i) |> Date.to_iso8601() end)

              counts =
                Repo.all(
                  from(l in query,
                    where: not is_nil(l.listened_at),
                    group_by: fragment("DATE(datetime(?, 'unixepoch'))", l.listened_at),
                    select: %{
                      date: fragment("DATE(datetime(?, 'unixepoch'))", l.listened_at),
                      plays: count(l.id)
                    }
                  )
                )
                |> Enum.map(&{&1.date, &1.plays})
                |> Map.new()

              Enum.map(dates, fn d -> %{date: d, plays: Map.get(counts, d, 0)} end)
            end

          _ ->
            []
        end

      "custom" ->
        # Calculate activity between earliest and latest listen in custom query
        earliest_ts = Repo.one(from(l in query, where: not is_nil(l.listened_at), select: min(l.listened_at)))
        latest_ts = Repo.one(from(l in query, where: not is_nil(l.listened_at), select: max(l.listened_at)))

        case {earliest_ts && DateTime.from_unix(earliest_ts), latest_ts && DateTime.from_unix(latest_ts)} do
          {{:ok, e_dt}, {:ok, l_dt}} ->
            e_date = DateTime.to_date(e_dt)
            l_date = DateTime.to_date(l_dt)
            diff_days = Date.diff(l_date, e_date)

            if diff_days > 60 do
              # Group by month
              raw_months =
                Repo.all(
                  from(l in query,
                    where: not is_nil(l.listened_at),
                    group_by: fragment("strftime('%Y-%m', datetime(?, 'unixepoch'))", l.listened_at),
                    select: %{
                      date: fragment("strftime('%Y-%m', datetime(?, 'unixepoch'))", l.listened_at),
                      plays: count(l.id)
                    },
                    order_by: [asc: fragment("strftime('%Y-%m', datetime(?, 'unixepoch'))", l.listened_at)]
                  )
                )

              counts = Enum.map(raw_months, &{&1.date, &1.plays}) |> Map.new()
              first_m = (List.first(raw_months) || %{date: "#{e_date.year}-#{String.pad_leading(to_string(e_date.month), 2, "0")}"}).date
              [start_y, start_m] = String.split(first_m, "-") |> Enum.map(&String.to_integer/1)

              total_months = max((l_date.year - start_y) * 12 + (l_date.month - start_m), 0)

              all_months =
                Enum.map(0..total_months, fn offset ->
                  m_total = start_m + offset
                  y = start_y + div(m_total - 1, 12)
                  m = rem(m_total - 1, 12) + 1
                  "#{y}-#{String.pad_leading(to_string(m), 2, "0")}"
                end)

              Enum.map(all_months, fn m -> %{date: m, plays: Map.get(counts, m, 0)} end)
            else
              # Group by day
              days_count = max(diff_days, 0)
              dates = Enum.map(0..days_count, fn i -> Date.add(e_date, i) |> Date.to_iso8601() end)

              counts =
                Repo.all(
                  from(l in query,
                    where: not is_nil(l.listened_at),
                    group_by: fragment("DATE(datetime(?, 'unixepoch'))", l.listened_at),
                    select: %{
                      date: fragment("DATE(datetime(?, 'unixepoch'))", l.listened_at),
                      plays: count(l.id)
                    }
                  )
                )
                |> Enum.map(&{&1.date, &1.plays})
                |> Map.new()

              Enum.map(dates, fn d -> %{date: d, plays: Map.get(counts, d, 0)} end)
            end

          _ ->
            []
        end

      _ ->
        []
    end
  end

  # ═══════════════════════════════════════════════════════════════
  # NAVIDROME ID EXTRACTION & COVER RESOLUTION
  # ═══════════════════════════════════════════════════════════════

  defp get_navidrome_ids_batch(listen_ids) when is_list(listen_ids) do
    if length(listen_ids) == 0 do
      %{}
    else
      Repo.all(
        from(l in Listen,
          where: l.id in ^listen_ids,
          select: %{id: l.id, metadata: l.metadata, additional_info: l.additional_info}
        )
      )
      |> Enum.map(fn listen ->
        navidrome_id = extract_navidrome_id(listen.metadata, listen.additional_info)
        {listen.id, navidrome_id}
      end)
      |> Enum.filter(fn {_id, nav_id} -> nav_id != nil end)
      |> Map.new()
    end
  end

  # Parse metadata helper
  defp parse_metadata(nil), do: %{}
  defp parse_metadata(""), do: %{}
  defp parse_metadata("{}"), do: %{}

  defp parse_metadata(metadata) when is_binary(metadata) do
    case Jason.decode(metadata) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  defp parse_metadata(metadata) when is_map(metadata), do: metadata
  defp parse_metadata(_), do: %{}

  # Extract release year from metadata
  defp extract_year(metadata) when is_map(metadata) do
    raw = metadata["release_year"] || metadata["year"] || metadata["mb_release_year"]

    case raw do
      year when is_integer(year) ->
        year

      year_str when is_binary(year_str) ->
        case Integer.parse(String.slice(year_str, 0, 4)) do
          {year, _} -> year
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp extract_year(_), do: nil

  # Extract navidrome_id from metadata or additional_info
  defp extract_navidrome_id(metadata, additional_info \\ nil) do
    meta_map = parse_metadata(metadata)
    info_map = parse_metadata(additional_info)

    meta_map["navidrome_id"] ||
      meta_map["coverArt"] ||
      meta_map["cover_art"] ||
      info_map["navidrome_id"] ||
      info_map["coverArt"] ||
      info_map["cover_art"]
  end

  defp resolve_cover_id_for_artist(artist_name) do
    case Repo.one(
      from(l in Listen,
        where: l.artist_name == ^artist_name and not is_nil(l.artist_name) and l.artist_name != "",
        where: fragment(
          "COALESCE(NULLIF(json_extract(?, '$.navidrome_id'), ''), NULLIF(json_extract(?, '$.coverArt'), ''), NULLIF(json_extract(?, '$.navidrome_id'), ''), NULLIF(json_extract(?, '$.coverArt'), '')) IS NOT NULL",
          l.metadata, l.metadata, l.additional_info, l.additional_info
        ),
        select: fragment(
          "COALESCE(NULLIF(json_extract(?, '$.navidrome_id'), ''), NULLIF(json_extract(?, '$.coverArt'), ''), NULLIF(json_extract(?, '$.navidrome_id'), ''), NULLIF(json_extract(?, '$.coverArt'), ''))",
          l.metadata, l.metadata, l.additional_info, l.additional_info
        ),
        order_by: [desc: l.id],
        limit: 1
      )
    ) do
      nil -> search_navidrome_for_cover(artist: artist_name)
      cover_id -> cover_id
    end
  end

  defp resolve_cover_id_for_album(album_name, artist_name) do
    query =
      from(l in Listen,
        where: l.release_name == ^album_name and not is_nil(l.release_name) and l.release_name != "",
        where: fragment(
          "COALESCE(NULLIF(json_extract(?, '$.navidrome_id'), ''), NULLIF(json_extract(?, '$.coverArt'), ''), NULLIF(json_extract(?, '$.navidrome_id'), ''), NULLIF(json_extract(?, '$.coverArt'), '')) IS NOT NULL",
          l.metadata, l.metadata, l.additional_info, l.additional_info
        ),
        select: fragment(
          "COALESCE(NULLIF(json_extract(?, '$.navidrome_id'), ''), NULLIF(json_extract(?, '$.coverArt'), ''), NULLIF(json_extract(?, '$.navidrome_id'), ''), NULLIF(json_extract(?, '$.coverArt'), ''))",
          l.metadata, l.metadata, l.additional_info, l.additional_info
        ),
        order_by: [desc: l.id],
        limit: 1
      )

    query =
      if artist_name && artist_name != "" and artist_name != "N/A" do
        where(query, [l], l.artist_name == ^artist_name)
      else
        query
      end

    case Repo.one(query) do
      nil -> search_navidrome_for_cover(album: album_name, artist: artist_name)
      cover_id -> cover_id
    end
  end

  defp resolve_cover_id_for_track(track_name, artist_name) do
    query =
      from(l in Listen,
        where: l.track_name == ^track_name and not is_nil(l.track_name) and l.track_name != "",
        where: fragment(
          "COALESCE(NULLIF(json_extract(?, '$.navidrome_id'), ''), NULLIF(json_extract(?, '$.coverArt'), ''), NULLIF(json_extract(?, '$.navidrome_id'), ''), NULLIF(json_extract(?, '$.coverArt'), '')) IS NOT NULL",
          l.metadata, l.metadata, l.additional_info, l.additional_info
        ),
        select: fragment(
          "COALESCE(NULLIF(json_extract(?, '$.navidrome_id'), ''), NULLIF(json_extract(?, '$.coverArt'), ''), NULLIF(json_extract(?, '$.navidrome_id'), ''), NULLIF(json_extract(?, '$.coverArt'), ''))",
          l.metadata, l.metadata, l.additional_info, l.additional_info
        ),
        order_by: [desc: l.id],
        limit: 1
      )

    query =
      if artist_name && artist_name != "" and artist_name != "N/A" do
        where(query, [l], l.artist_name == ^artist_name)
      else
        query
      end

    case Repo.one(query) do
      nil -> search_navidrome_for_cover(track: track_name, artist: artist_name)
      cover_id -> cover_id
    end
  end

  defp search_navidrome_for_cover(opts) do
    case Repo.one(from(c in AppApi.NavidromeCredential, order_by: [desc: c.id], limit: 1)) do
      nil ->
        nil

      cred ->
        password = AppApi.NavidromeCredential.decrypt_token(cred)

        if password do
          query_param = opts[:album] || opts[:track] || opts[:artist] || ""

          params = %{
            "query" => query_param,
            "u" => cred.username,
            "p" => password,
            "v" => "1.16.1",
            "c" => "VikingScrobbler",
            "f" => "json"
          }

          query_string = URI.encode_query(params)
          url = "#{cred.url}/rest/search3?#{query_string}"

          case HTTPoison.get(url, [], recv_timeout: 3000) do
            {:ok, %{status_code: 200, body: body}} ->
              case Jason.decode(body) do
                {:ok, %{"subsonic-response" => %{"searchResult3" => result}}} ->
                  album_cover =
                    if opts[:album] do
                      albums = result["album"] || []
                      matched =
                        Enum.find(albums, fn a ->
                          String.downcase(a["name"] || "") == String.downcase(opts[:album])
                        end) || List.first(albums)

                      matched && (matched["coverArt"] || matched["id"])
                    end

                  song_cover =
                    if opts[:track] || is_nil(album_cover) do
                      songs = result["song"] || []
                      matched =
                        if opts[:track] do
                          Enum.find(songs, fn s ->
                            String.downcase(s["title"] || "") == String.downcase(opts[:track])
                          end) || List.first(songs)
                        else
                          List.first(songs)
                        end

                      matched && (matched["coverArt"] || matched["id"])
                    end

                  artist_cover =
                    if opts[:artist] && is_nil(album_cover) && is_nil(song_cover) do
                      artists = result["artist"] || []
                      matched =
                        Enum.find(artists, fn a ->
                          String.downcase(a["name"] || "") == String.downcase(opts[:artist])
                        end) || List.first(artists)

                      matched && (matched["coverArt"] || matched["artistImageUrl"] || matched["id"])
                    end

                  album_cover || song_cover || artist_cover

                _ ->
                  nil
              end

            _ ->
              nil
          end
        else
          nil
        end
    end
  rescue
    _ -> nil
  end

  # DELETE /api/listens/:id
  def delete_listen(conn, %{"id" => id}) do
    case Repo.get(Listen, id) do
      nil ->
        conn
        |> put_status(:not_found)
        |> json(%{success: false, error: "Listen not found"})

      listen ->
        user_name = listen.user_name

        case Repo.delete(listen) do
          {:ok, _} ->
            try do
              AppApiWeb.Endpoint.broadcast!("scrobbles:#{user_name}", "listen_deleted", %{id: id})
            rescue
              _ -> :ok
            end

            json(conn, %{success: true, message: "Listen deleted successfully"})

          {:error, _} ->
            conn
            |> put_status(:internal_server_error)
            |> json(%{success: false, error: "Failed to delete listen"})
        end
    end
  end
end
