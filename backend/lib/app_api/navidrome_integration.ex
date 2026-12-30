defmodule AppApi.NavidromeIntegration do
  @moduledoc """
  Hybrid Zero-Config Navidrome Integration
  Priority: DB Credentials > Auto-Discovery > ENV > MusicBrainz
  """

  require Logger
  alias AppApi.{Repo, Listen, NavidromeCredential}
  import Ecto.Query

  # === PUBLIC API ===

  @doc """
  Auto-enriches listen using hybrid credential resolution
  """
  def enrich_listen_from_navidrome(%Listen{} = listen) do
    with {:ok, navidrome_config} <- resolve_navidrome_config(listen),
         {:ok, song_data} <-
           search_song(
             navidrome_config.url,
             navidrome_config.username,
             navidrome_config.password,
             listen.artist_name,
             listen.track_name,
             listen.release_name
           ) do
      update_listen_with_navidrome_data(listen, song_data)
    else
      {:error, reason} ->
        Logger.debug("Navidrome enrichment failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Get currently playing track and player information from Navidrome.
  Returns {:ok, %{player: \"Feishin [feishin/Windows]\", ...}} or {:error, reason}
  """
  def get_now_playing(navidrome_url, username, password) do
    params = %{
      "u" => username,
      "p" => password,
      "v" => "1.16.1",
      "c" => "VikingScrobbler",
      "f" => "json"
    }

    query_string = URI.encode_query(params)
    url = "#{navidrome_url}/rest/getNowPlaying?#{query_string}"

    case HTTPoison.get(url, [], recv_timeout: 3000) do
      {:ok, %{status_code: 200, body: body}} ->
        parse_now_playing_response(body, username)

      {:ok, %{status_code: code}} ->
        {:error, "HTTP #{code}"}

      {:error, reason} ->
        {:error, "Request failed: #{inspect(reason)}"}
    end
  end

  @doc """
  Parse player name from Navidrome format: \"Feishin [feishin/Windows]\"
  Returns %{player: \"Feishin\", client: \"feishin\", platform: \"Windows\"}
  """
  def parse_player_name(nil), do: %{player: "Unknown", client: nil, platform: nil}

  def parse_player_name(player_string) when is_binary(player_string) do
    # Extract player name and details from format: "Feishin [feishin/Windows]"
    case Regex.run(~r/^([^\[]+)\s*\[([^\/]+)\/([^\]]+)\]/, player_string) do
      [_, player_name, client, platform] ->
        %{
          player: String.trim(player_name),
          client: String.trim(client),
          platform: String.trim(platform)
        }

      _ ->
        # Fallback: just use the raw string
        %{
          player: String.trim(player_string),
          client: nil,
          platform: nil
        }
    end
  end

  @doc """
  Resolve Navidrome configuration for a listen using hybrid approach.
  Returns {:ok, %{url: ..., username: ..., password: ...}} or {:error, reason}
  """
  def resolve_navidrome_config(listen) do
    user_name = listen.user_name

    # Priority 1: DB Credentials
    case get_db_credentials(user_name) do
      {:ok, config} ->
        Logger.debug("Using stored credentials for #{user_name}")
        {:ok, config}

      {:error, _} ->
        # Priority 2: Auto-Discovery from origin_url
        case auto_discover_from_listen(listen) do
          {:ok, config} ->
            Logger.info("✅ Auto-discovered Navidrome from origin_url")
            # Speichere für zukünftige Verwendung
            save_credentials(user_name, config.url, config.username, config.password, true)
            {:ok, config}

          {:error, _} ->
            # Priority 3: Network Scan
            case scan_network_for_navidrome(user_name) do
              {:ok, config} ->
                Logger.info("✅ Auto-discovered Navidrome via network scan")
                {:ok, config}

              {:error, _} ->
                # Priority 4: ENV Variables
                case get_env_credentials() do
                  {:ok, config} ->
                    Logger.debug("Using ENV credentials")
                    {:ok, config}

                  {:error, _} ->
                    {:error, :no_navidrome_config}
                end
            end
        end
    end
  end

  defp parse_now_playing_response(body, target_username) do
    case Jason.decode(body) do
      {:ok, %{"subsonic-response" => %{"nowPlaying" => %{"entry" => entries}}}}
      when is_list(entries) ->
        # Find entry for target user
        user_entry =
          Enum.find(entries, fn entry ->
            entry["username"] == target_username
          end)

        case user_entry do
          nil ->
            {:error, :no_active_session}

          entry ->
            player_info = %{
              player_name: entry["playerName"] || "Unknown Player",
              username: entry["username"],
              minutes_ago: entry["minutesAgo"],
              player_id: entry["playerId"],
              artist: entry["artist"],
              title: entry["title"]
            }

            {:ok, player_info}
        end

      {:ok, %{"subsonic-response" => %{"nowPlaying" => %{}}}} ->
        {:error, :no_active_playback}

      {:ok, _other} ->
        {:error, :invalid_response}

      {:error, reason} ->
        {:error, {:json_decode, reason}}
    end
  end

  @doc """
  Fetch player info for a recent listen by checking Navidrome's now playing.
  Returns player name string or nil if not found.
  """
  def fetch_player_info_for_listen(%Listen{} = listen) do
    with {:ok, navidrome_config} <- resolve_navidrome_config(listen),
         {:ok, player_info} <-
           get_now_playing(
             navidrome_config.url,
             navidrome_config.username,
             navidrome_config.password
           ) do
      # Verify this is the right track (match within last 2 minutes)
      if player_info.minutes_ago <= 2 &&
           String.downcase(player_info.artist || "") == String.downcase(listen.artist_name) &&
           String.downcase(player_info.title || "") == String.downcase(listen.track_name) do
        {:ok, parse_player_name(player_info.player_name)}
      else
        {:error, :track_mismatch}
      end
    else
      error -> error
    end
  end

  @doc """
  Batch enrich recent listens without genres for a specific user.
  Returns count of successfully enriched listens.

  ## Examples

      iex> AppApi.NavidromeIntegration.enrich_recent_listens(\"viking_user\", 50)
      42
  """
  def enrich_recent_listens(user_name, count \\ 50)
      when is_binary(user_name) and is_integer(count) do
    Logger.info("🔄 Starting batch enrichment for #{user_name}, limit: #{count}")

    # Query für Listens ohne Genres
    query =
      from(l in Listen,
        where: l.user_name == ^user_name,
        where: fragment("? NOT LIKE '%genres%'", l.metadata) or l.metadata == "{}",
        order_by: [desc: l.listened_at],
        limit: ^count
      )

    listens = Repo.all(query)
    total = length(listens)

    if total == 0 do
      Logger.info("✅ No listens found without genres")
      0
    else
      Logger.info("📊 Found #{total} listens without genres, enriching...")

      # Enrich jeden Listen mit Rate Limiting
      enriched_count =
        listens
        |> Enum.with_index(1)
        |> Enum.map(fn {listen, index} ->
          Logger.info(
            "Processing #{index}/#{total}: #{listen.artist_name} - #{listen.track_name}"
          )

          case enrich_listen_from_navidrome(listen) do
            {:ok, _} ->
              # Rate limiting (5 requests/sec)
              :timer.sleep(200)
              1

            {:error, reason} ->
              Logger.debug("Skipped listen #{listen.id}: #{inspect(reason)}")
              :timer.sleep(100)
              0
          end
        end)
        |> Enum.sum()

      Logger.info("✅ Batch enrichment completed: #{enriched_count}/#{total} listens enriched")

      enriched_count
    end
  end

  @doc """
  Test connection and optionally save credentials
  """
  def test_and_save_connection(url, username, password, user_name, save \\ true) do
    case test_connection(url, username, password) do
      {:ok, _} when save ->
        save_credentials(user_name, url, username, password, false)
        {:ok, "Connected and saved"}

      {:ok, msg} ->
        {:ok, msg}

      error ->
        error
    end
  end

  @doc """
  Get connection status for user
  """
  def get_connection_status(user_name) do
    case Repo.get_by(NavidromeCredential, user_name: user_name) do
      nil ->
        %{connected: false, source: "none"}

      cred ->
        %{
          connected: true,
          url: cred.url,
          username: cred.username,
          last_verified: cred.last_verified,
          auto_discovered: cred.auto_discovered,
          source: if(cred.auto_discovered, do: "auto", else: "manual")
        }
    end
  end

  # === HYBRID CONFIG RESOLUTION ===

  # === PRIORITY 1: DATABASE CREDENTIALS ===

  defp get_db_credentials(user_name) do
    case Repo.get_by(NavidromeCredential, user_name: user_name) do
      nil ->
        {:error, :not_found}

      cred ->
        token = NavidromeCredential.decrypt_token(cred)

        if token do
          {:ok,
           %{
             url: cred.url,
             username: cred.username,
             password: token
           }}
        else
          {:error, :decryption_failed}
        end
    end
  end

  defp save_credentials(user_name, url, username, password, auto_discovered) do
    %NavidromeCredential{}
    |> NavidromeCredential.changeset(%{
      user_name: user_name,
      url: url,
      username: username,
      token: password,
      last_verified: DateTime.utc_now(),
      auto_discovered: auto_discovered
    })
    |> Repo.insert(
      on_conflict: {:replace_all_except, [:inserted_at]},
      conflict_target: [:user_name, :url]
    )
  end

  # === PRIORITY 2: AUTO-DISCOVERY FROM ORIGIN_URL ===

  defp auto_discover_from_listen(listen) do
    additional_info = listen.additional_info || %{}

    case additional_info["origin_url"] do
      nil ->
        {:error, :no_origin_url}

      origin_url ->
        extract_navidrome_from_origin(origin_url, listen.user_name)
    end
  end

  defp extract_navidrome_from_origin(origin_url, username) do
    case URI.parse(origin_url) do
      %URI{scheme: scheme, host: host, port: port} when not is_nil(host) ->
        base_url = build_url(scheme, host, port)

        # Versuche mit gängigen Default-Credentials
        test_credentials = [
          {username, username},
          {username, "navidrome"},
          {"admin", "admin"}
        ]

        Enum.find_value(test_credentials, {:error, :auth_failed}, fn {user, pass} ->
          case test_connection(base_url, user, pass) do
            {:ok, _} ->
              {:ok, %{url: base_url, username: user, password: pass}}

            _ ->
              nil
          end
        end)

      _ ->
        {:error, :invalid_origin_url}
    end
  end

  defp build_url(scheme, host, nil), do: "#{scheme}://#{host}"
  defp build_url(scheme, host, port), do: "#{scheme}://#{host}:#{port}"

  # === PRIORITY 3: NETWORK SCAN ===

  defp scan_network_for_navidrome(username) do
    candidates = [
      "http://navidrome:4533",
      "http://navidrome:4000",
      "http://localhost:4533",
      "http://127.0.0.1:4533",
      "http://host.docker.internal:4533",
      "http://#{get_docker_gateway()}:4533",
      "http://192.168.0.1:4533",
      "http://192.168.1.1:4533",
      "http://192.168.178.1:4533"
    ]

    Enum.find_value(candidates, {:error, :not_found}, fn url ->
      case test_connection(url, username, username) do
        {:ok, _} ->
          Logger.info("✅ Found Navidrome at #{url}")
          {:ok, %{url: url, username: username, password: username}}

        _ ->
          nil
      end
    end)
  end

  defp get_docker_gateway do
    case System.cmd("ip", ["route", "show", "default"]) do
      {output, 0} ->
        output
        |> String.split()
        |> Enum.at(2)
        |> to_string()

      _ ->
        "172.17.0.1"
    end
  rescue
    _ -> "172.17.0.1"
  end

  # === PRIORITY 4: ENV VARIABLES ===

  defp get_env_credentials do
    config = %{
      url: System.get_env("NAVIDROME_URL"),
      username: System.get_env("NAVIDROME_USERNAME"),
      password: System.get_env("NAVIDROME_PASSWORD")
    }

    if config.url && config.username && config.password do
      {:ok, config}
    else
      {:error, :env_not_configured}
    end
  end

  # === SUBSONIC API ===

  def test_connection(url, username, password) do
    params = %{
      "u" => username,
      "p" => password,
      "v" => "1.16.1",
      "c" => "VikingScrobbler",
      "f" => "json"
    }

    query_string = URI.encode_query(params)
    test_url = "#{url}/rest/ping?#{query_string}"

    case HTTPoison.get(test_url, [], recv_timeout: 2000) do
      {:ok, %{status_code: 200, body: body}} ->
        case Jason.decode(body) do
          {:ok, %{"subsonic-response" => %{"status" => "ok"}}} ->
            {:ok, "Connection successful"}

          _ ->
            {:error, "Invalid response"}
        end

      {:ok, %{status_code: 401}} ->
        {:error, "Invalid credentials"}

      {:ok, %{status_code: code}} ->
        {:error, "HTTP #{code}"}

      {:error, %HTTPoison.Error{reason: reason}} ->
        {:error, "Connection failed: #{reason}"}
    end
  end

  @doc """
  Clean track name by stripping quotes, featured artists, remastered tags, etc.
  """
  def clean_track_name(nil), do: ""
  def clean_track_name(track) when is_binary(track) do
    track
    |> String.replace(~r/^[\s"'“”„«»]+|[\s"'“”„«»]+$/, "")
    |> String.replace(~r/\s*[\(\[](?:feat\.?|ft\.?|featuring|with)\s+[^)\]]+[\)\]]/i, "")
    |> String.replace(~r/\s*-\s*(?:feat\.?|ft\.?|featuring|with)\s+.+$/i, "")
    |> String.replace(~r/\s*[\(\[](?:remaster(?:ed)?(?:\s+\d{4})?|live|mono|stereo|radio edit|original mix)[\)\]]/i, "")
    |> String.replace(~r/^[\s"'“”„«»]+|[\s"'“”„«»]+$/, "")
    |> String.trim()
  end

  @doc """
  Clean artist name by stripping featured artists.
  """
  def clean_artist_name(nil), do: ""
  def clean_artist_name(artist) when is_binary(artist) do
    artist
    |> String.replace(~r/^[\s"'“”„«»]+|[\s"'“”„«»]+$/, "")
    |> String.replace(~r/\s*[\(\[](?:feat\.?|ft\.?|featuring|with)\s+[^)\]]+[\)\]]/i, "")
    |> String.replace(~r/\s+(?:feat\.?|ft\.?|featuring|with)\s+.+$/i, "")
    |> String.replace(~r/^[\s"'“”„«»]+|[\s"'“”„«»]+$/, "")
    |> String.trim()
  end

  defp search_song(navidrome_url, username, password, artist, track, album \\ nil) do
    clean_t = clean_track_name(track)
    clean_a = clean_artist_name(artist)

    stripped_t =
      clean_t
      |> String.replace(~r/[^\p{L}\p{N}\s]/u, " ")
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

    queries =
      [
        # Query 1: Cleaned artist + clean track
        if(clean_t != "" and clean_a != "", do: "#{clean_a} #{clean_t}"),
        # Query 2: Original query
        "#{artist} #{track}",
        # Query 3: Punctuation-stripped track (e.g. "Ce Sont Des Agitateurs !" -> "Assassin Ce Sont Des Agitateurs")
        if(stripped_t != "" and stripped_t != clean_t, do: "#{clean_a} #{stripped_t}"),
        # Query 4: Clean track alone
        clean_t,
        # Query 5: Stripped track alone
        if(stripped_t != "" and stripped_t != clean_t, do: stripped_t),
        # Query 6: Clean track + album
        if(album && album != "", do: "#{clean_t} #{album}")
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    do_search_queries(navidrome_url, username, password, queries, artist, track, album)
  end

  defp do_search_queries(_url, _user, _pass, [], _artist, _track, _album), do: {:error, :no_results}

  defp do_search_queries(url, user, pass, [query | rest], artist, track, album) do
    params = %{
      "u" => user,
      "p" => pass,
      "v" => "1.16.1",
      "c" => "VikingScrobbler",
      "f" => "json",
      "query" => query,
      "songCount" => 10
    }

    query_string = URI.encode_query(params)
    search_url = "#{url}/rest/search3?#{query_string}"

    case HTTPoison.get(search_url, [], recv_timeout: 5000) do
      {:ok, %{status_code: 200, body: body}} ->
        case parse_search_response(body, artist, track, album) do
          {:ok, song} ->
            {:ok, song}

          _ ->
            do_search_queries(url, user, pass, rest, artist, track, album)
        end

      _ ->
        do_search_queries(url, user, pass, rest, artist, track, album)
    end
  end

  defp parse_search_response(body, artist, track, album \\ nil) do
    case Jason.decode(body) do
      {:ok, %{"subsonic-response" => %{"searchResult3" => result}}} ->
        songs =
          case result["song"] do
            nil -> []
            list when is_list(list) -> list
            single when is_map(single) -> [single]
          end

        if length(songs) > 0 do
          clean_track = clean_track_name(track) |> String.downcase()
          clean_artist = clean_artist_name(artist) |> String.downcase()
          clean_album = if album, do: String.downcase(album), else: ""
          raw_track = String.downcase(track || "")
          raw_artist = String.downcase(artist || "")

          stripped_track =
            clean_track
            |> String.replace(~r/[^\p{L}\p{N}\s]/u, " ")
            |> String.replace(~r/\s+/, " ")
            |> String.trim()

          matched_song =
            # 1. Exact match with same album (Highest confidence)
            (clean_album != "" &&
               Enum.find(songs, fn song ->
                 s_art = String.downcase(song["artist"] || "")
                 s_title = String.downcase(song["title"] || "")
                 s_alb = String.downcase(song["album"] || "")
                 (s_art == raw_artist or s_art == clean_artist) and
                   (s_title == raw_track or s_title == clean_track or (stripped_track != "" and String.contains?(s_title, stripped_track))) and
                   (s_alb == clean_album or String.contains?(s_alb, clean_album) or String.contains?(clean_album, s_alb))
               end)) ||
            # 2. Exact match on artist and title
            Enum.find(songs, fn song ->
              s_art = String.downcase(song["artist"] || "")
              s_title = String.downcase(song["title"] || "")
              (s_art == raw_artist or s_art == clean_artist) and
                (s_title == raw_track or s_title == clean_track)
            end) ||
            # 3. Normalized match (cleaned artist & track match)
            Enum.find(songs, fn song ->
              s_art = clean_artist_name(song["artist"] || "") |> String.downcase()
              s_title = clean_track_name(song["title"] || "") |> String.downcase()
              (s_art == clean_artist or s_art == raw_artist) and
                (s_title == clean_track or s_title == raw_track or
                 (stripped_track != "" and (String.contains?(s_title, stripped_track) or String.contains?(stripped_track, s_title))))
            end) ||
            # 4. Same album + partial title match
            (clean_album != "" &&
               Enum.find(songs, fn song ->
                 s_title = clean_track_name(song["title"] || "") |> String.downcase()
                 s_alb = String.downcase(song["album"] || "")
                 (s_title == clean_track or (stripped_track != "" and String.contains?(s_title, stripped_track))) and
                   (s_alb == clean_album or String.contains?(s_alb, clean_album))
               end)) ||
            # 5. Partial title match
            Enum.find(songs, fn song ->
              s_title = clean_track_name(song["title"] || "") |> String.downcase()
              s_title == clean_track or (stripped_track != "" and String.contains?(s_title, stripped_track))
            end) ||
            # 6. Fallback to first result
            List.first(songs)

          extract_metadata(matched_song)
        else
          {:error, :no_results}
        end

      _ ->
        {:error, :invalid_response}
    end
  end

  defp extract_metadata(song) do
    codec = normalize_codec(song["codec"], song["suffix"], song["contentType"])

    metadata = %{
      "genre" => song["genre"],
      "genres" => parse_genres(song["genre"]),
      "album" => song["album"],
      "year" => song["year"],
      "duration_ms" => (song["duration"] || 0) * 1000,
      "tracknumber" => song["track"],
      "discnumber" => song["discNumber"],
      "bitrate" => positive_int_or_nil(song["bitRate"]),
      "format" => song["suffix"],
      "codec" => codec,
      "samplingRate" => positive_int_or_nil(song["samplingRate"]),
      "bitDepth" => positive_int_or_nil(song["bitDepth"]),
      "channelCount" => positive_int_or_nil(song["channelCount"]),
      "contentType" => song["contentType"],
      "path" => song["path"],
      "navidrome_id" => song["id"],
      "coverArt" => song["coverArt"]
    }

    {:ok, metadata}
  end

  defp normalize_codec(codec, suffix, content_type) do
    cond do
      is_binary(codec) and String.trim(codec) != "" ->
        codec |> String.trim() |> String.downcase()

      is_binary(suffix) and String.trim(suffix) != "" ->
        suffix |> String.trim() |> String.downcase()

      is_binary(content_type) and String.contains?(content_type, "/") ->
        content_type
        |> String.split("/")
        |> List.last()
        |> String.split(";")
        |> List.first()
        |> String.trim()
        |> String.downcase()
        |> case do
          "mpeg" -> "mp3"
          "x-flac" -> "flac"
          "x-wav" -> "wav"
          "x-ms-wma" -> "wma"
          "x-aiff" -> "aiff"
          "mp4" -> "aac"
          "" -> nil
          other -> other
        end

      true ->
        nil
    end
  end

  defp positive_int_or_nil(val) when is_integer(val) and val > 0, do: val
  defp positive_int_or_nil(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {int, _} when int > 0 -> int
      _ -> nil
    end
  end
  defp positive_int_or_nil(_), do: nil

  defp parse_genres(nil), do: []

  defp parse_genres(genre_string) when is_binary(genre_string) do
    genre_string
    |> String.split(~r/[;,\/]/)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.take(5)
  end

  defp update_listen_with_navidrome_data(listen, navidrome_data) do
    genres = navidrome_data["genres"]

    has_info =
      (genres && length(genres) > 0) ||
      navidrome_data["navidrome_id"] ||
      navidrome_data["coverArt"] ||
      navidrome_data["year"] ||
      navidrome_data["album"] ||
      navidrome_data["bitrate"] ||
      navidrome_data["format"] ||
      navidrome_data["codec"] ||
      navidrome_data["samplingRate"] ||
      navidrome_data["bitDepth"]

    if has_info do
      # CRITICAL: Reload from DB to get latest additional_info (includes media_player etc.)
      fresh_listen = Repo.get!(Listen, listen.id)
      
      current_metadata = parse_metadata(fresh_listen.metadata)
      current_additional_info = fresh_listen.additional_info || %{}

      # INFO: Log what we're getting from Navidrome
      Logger.info(
        "🔍 Navidrome bitrate=#{inspect(navidrome_data["bitrate"])}, format=#{inspect(navidrome_data["format"])}, " <>
          "codec=#{inspect(navidrome_data["codec"])}, samplingRate=#{inspect(navidrome_data["samplingRate"])}, " <>
          "bitDepth=#{inspect(navidrome_data["bitDepth"])}"
      )

      # Merge selected Navidrome fields into metadata (only when present)
      extra_metadata =
        %{}
        |> maybe_put(navidrome_data, "genres", genres)
        |> maybe_put(navidrome_data, "year", navidrome_data["year"])
        |> maybe_put(navidrome_data, "album", navidrome_data["album"])
        |> maybe_put(navidrome_data, "duration_ms", navidrome_data["duration_ms"])
        |> maybe_put(navidrome_data, "tracknumber", navidrome_data["tracknumber"])
        |> maybe_put(navidrome_data, "discnumber", navidrome_data["discnumber"])
        |> maybe_put(navidrome_data, "bitrate", navidrome_data["bitrate"])
        |> maybe_put(navidrome_data, "format", navidrome_data["format"])
        |> maybe_put(navidrome_data, "codec", navidrome_data["codec"])
        |> maybe_put(navidrome_data, "samplingRate", navidrome_data["samplingRate"])
        |> maybe_put(navidrome_data, "bitDepth", navidrome_data["bitDepth"])
        |> maybe_put(navidrome_data, "channelCount", navidrome_data["channelCount"])
        |> maybe_put(navidrome_data, "contentType", navidrome_data["contentType"])
        |> maybe_put(navidrome_data, "path", navidrome_data["path"])
        |> maybe_put(navidrome_data, "navidrome_id", navidrome_data["navidrome_id"])
        |> maybe_put(navidrome_data, "coverArt", navidrome_data["coverArt"])
        |> Map.put("source", "navidrome_id3")

      # Merge audio quality fields into additional_info (use maybe_put to skip nils)
      updated_additional_info =
        current_additional_info
        |> maybe_put(navidrome_data, "originalBitRate", navidrome_data["bitrate"])
        |> maybe_put(navidrome_data, "originalFormat", navidrome_data["format"])
        |> maybe_put(navidrome_data, "originalCodec", navidrome_data["codec"])
        |> maybe_put(navidrome_data, "originalSamplingRate", navidrome_data["samplingRate"])
        |> maybe_put(navidrome_data, "originalBitDepth", navidrome_data["bitDepth"])
        |> maybe_put(navidrome_data, "originalChannelCount", navidrome_data["channelCount"])
        |> maybe_put(navidrome_data, "originalContentType", navidrome_data["contentType"])

      Logger.info("🔍 Updated additional_info keys: #{inspect(Map.keys(updated_additional_info))}")

      new_metadata = Map.merge(current_metadata, extra_metadata)

      changeset =
        fresh_listen
        |> Ecto.Changeset.change(%{
          metadata: Jason.encode!(new_metadata),
          additional_info: updated_additional_info,
          duration_ms: fresh_listen.duration_ms || navidrome_data["duration_ms"],
          tracknumber: fresh_listen.tracknumber || navidrome_data["tracknumber"],
          discnumber: fresh_listen.discnumber || navidrome_data["discnumber"]
        })

      case Repo.update(changeset) do
        {:ok, updated_listen} ->
          Logger.info("✅ Enriched listen #{listen.id} from Navidrome ID3: #{inspect(genres)}")

          # Notify connected clients that this listen was enriched
          try do
            AppApiWeb.Endpoint.broadcast!("scrobbles:#{listen.user_name}", "listen_enriched", %{
              listen_id: updated_listen.id,
              track_name: updated_listen.track_name,
              artist_name: updated_listen.artist_name
            })
          rescue
            _ -> Logger.debug("Navidrome broadcast failed or endpoint not available")
          end

          {:ok, updated_listen}

        {:error, changeset} ->
          Logger.error("Failed to update listen: #{inspect(changeset.errors)}")
          {:error, :update_failed}
      end
    else
      {:error, :no_metadata_found}
    end
  end

  defp parse_metadata(nil), do: %{}

  defp parse_metadata(str) when is_binary(str) do
    case Jason.decode(str) do
      {:ok, map} -> map
      _ -> %{}
    end
  end

  # Helper: put key/value into acc only when value is present (non-nil)
  defp maybe_put(acc, _source_map, _key, nil), do: acc

  defp maybe_put(acc, _source_map, key, value) do
    Map.put(acc, key, value)
  end

  # Public: fetch embedded picture for a given Listen. Returns {:ok, {mime, binary}} or {:error, reason}
  def fetch_embedded_picture(%Listen{} = listen) do
    meta = parse_metadata(listen.metadata)

    img = Map.get(meta, "embedded_picture") || Map.get(meta, "picture")

    if is_binary(img) and String.starts_with?(img, "data:") do
      {:ok, img}
    else
      with {:ok, nav_config} <- resolve_navidrome_config(listen),
           {:ok, song_meta} <-
             search_song(
               nav_config.url,
               nav_config.username,
               nav_config.password,
               listen.artist_name,
               listen.track_name
             ),
           stream_url = build_stream_url(nav_config, song_meta),
           {:ok, resp} <-
             HTTPoison.get(stream_url, [], recv_timeout: 15_000, follow_redirect: true),
           {:ok, {mime, data}} <- parse_id3_apic(resp.body) do
        {:ok, {mime, data}}
      else
        error ->
          Logger.debug("Embedded picture fetch failed: #{inspect(error)}")
          {:error, :no_embedded_picture}
      end
    end
  end

  defp build_stream_url(%{url: url, username: u, password: p}, song_meta) do
    params = %{"u" => u, "p" => p, "v" => "1.16.1", "c" => "VikingScrobbler"}
    q = URI.encode_query(params)

    cond do
      song_meta["navidrome_id"] -> "#{url}/rest/stream.view?#{q}&id=#{song_meta["navidrome_id"]}"
      song_meta["path"] -> "#{url}/rest/stream.view?#{q}&path=#{URI.encode(song_meta["path"])}"
      true -> "#{url}/rest/stream.view?#{q}"
    end
  end

  # Minimal ID3 APIC parser supporting v2.3/v2.4 frames
  defp parse_id3_apic(<<"ID3", _ver1, _ver2, _flags, sz1, sz2, sz3, sz4, rest::binary>>) do
    tag_size = synchsafe_to_int(<<sz1, sz2, sz3, sz4>>)
    tag_data = :binary.part(rest, 0, min(byte_size(rest), tag_size))
    parse_frames(tag_data)
  end

  defp parse_id3_apic(_), do: {:error, :not_id3}

  defp parse_frames(<<>>), do: {:error, :no_apic}

  defp parse_frames(bin), do: parse_frames(bin, 0)

  defp parse_frames(bin, offset) when byte_size(bin) - offset < 10, do: {:error, :no_apic}

  defp parse_frames(bin, offset) do
    header = :binary.part(bin, offset, 10)
    <<id::binary-4, size_b1, size_b2, size_b3, size_b4, _flags::binary-2>> = header
    size = :binary.decode_unsigned(<<size_b1, size_b2, size_b3, size_b4>>)
    frame_start = offset + 10
    frame_end = frame_start + size

    if frame_end > byte_size(bin) do
      {:error, :truncated}
    else
      frame = :binary.part(bin, frame_start, size)

      case id do
        "APIC" -> parse_apic_frame(frame)
        _ -> parse_frames(bin, frame_end)
      end
    end
  end

  defp parse_apic_frame(<<encoding, rest::binary>>) do
    case String.split(rest, <<0>>, parts: 2) do
      [mime_bin, rest2] ->
        mime = to_string(mime_bin)
        <<_pic_type, desc_and_data::binary>> = rest2

        case String.split(desc_and_data, <<0>>, parts: 2) do
          [_desc, image_data] -> {:ok, {mime, image_data}}
          _ -> {:error, :invalid_apic}
        end

      _ ->
        {:error, :invalid_apic}
    end
  end

  defp synchsafe_to_int(<<a, b, c, d>>) do
    import Bitwise
    (a &&& 0x7F) <<< 21 ||| (b &&& 0x7F) <<< 14 ||| (c &&& 0x7F) <<< 7 ||| (d &&& 0x7F)
  end
end
