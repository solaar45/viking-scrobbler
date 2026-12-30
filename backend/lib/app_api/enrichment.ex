defmodule AppApi.Enrichment do
  @moduledoc """
  Granular metadata enrichment for imported listens.
  
  Provides field-specific scanning and enrichment:
  - Genres (genres/genre)
  - Release Year (year/release_year)
  - Navidrome ID (navidrome_id)

  Strategy:
  1. Try Navidrome Subsonic API (primary source) via NavidromeIntegration
  2. Fallback to Album Sibling Inheritance (from other tracks on same album in local DB)
  """

  require Logger
  import Ecto.Query
  alias AppApi.{Repo, Listen, NavidromeIntegration}

  @doc """
  Scan database for listens with granular missing metadata breakdown.
  Returns detailed stats per field.

  ## Returns
  ```elixir
  {:ok, %{
    total_listens: 1234,
    missing_genres: 42,
    missing_year: 18,
    missing_navidrome_id: 156,
    missing_any: 180  # Union of all missing fields
  }}
  ```
  """
  def scan_missing_metadata(user_name) do
    total_query =
      from l in Listen,
        where: l.user_name == ^user_name,
        select: count(l.id)

    total_listens = Repo.one(total_query)

    %{
      total_listens: total_listens,
      missing_genres: count_missing_genres(user_name),
      missing_year: count_missing_year(user_name),
      missing_navidrome_id: count_missing_navidrome_id(user_name),
      missing_any: count_missing_any(user_name)
    }
    |> then(&{:ok, &1})
  end

  @doc """
  Get IDs of listens missing specific field.
  
  ## Examples
      iex> get_listens_missing(:genres, "viking_user", 100)
      [%Listen{id: 1, ...}, ...]
  """
  def get_listens_missing(field, user_name, limit \\ 1000) when field in [:genres, :year, :navidrome_id] do
    case field do
      :genres -> get_listens_missing_genres(user_name, limit)
      :year -> get_listens_missing_year(user_name, limit)
      :navidrome_id -> get_listens_missing_navidrome_id(user_name, limit)
    end
  end

  @doc """
  Enrich specific metadata field for user's listens.

  ## Options
    - field: :genres | :year | :navidrome_id | :all (default: :all)
    - batch_size: Number of tracks per batch (default: 50)
    - limit: Max total tracks to process (default: 1000)

  ## Examples
      iex> enrich_metadata("viking_user", field: :genres, limit: 100)
      {:ok, %{processed: 42, enriched: 38, failed: 4, skipped: 0}}
  """
  def enrich_metadata(user_name, opts \\ []) do
    field = Keyword.get(opts, :field, :all)
    batch_size = Keyword.get(opts, :batch_size, 50)
    limit = Keyword.get(opts, :limit, 1000)

    listens =
      case field do
        :all -> get_listens_needing_enrichment(user_name, limit)
        specific -> get_listens_missing(specific, user_name, limit)
      end

    if Enum.empty?(listens) do
      {:ok, %{processed: 0, enriched: 0, failed: 0, skipped: 0}}
    else
      total_count = length(listens)
      Logger.info("🚀 Starting enrichment: #{total_count} tracks to process")

      results =
        listens
        |> Enum.with_index(1)
        |> Enum.chunk_every(batch_size)
        |> Enum.reduce(%{processed: 0, enriched: 0, failed: 0, skipped: 0}, fn batch, acc ->
          batch_result = process_batch(batch, field, total_count)
          Process.sleep(1000)

          %{
            processed: acc.processed + batch_result.processed,
            enriched: acc.enriched + batch_result.enriched,
            failed: acc.failed + batch_result.failed,
            skipped: acc.skipped + batch_result.skipped
          }
        end)

      Logger.info(
        "✅ Enrichment complete! Enriched: #{results.enriched}, Failed: #{results.failed}, Skipped: #{results.skipped}"
      )

      {:ok, results}
    end
  end

  # === DEPRECATED: Backward compatibility ===
  def enrich_missing_metadata(user_name, opts \\ []) do
    Logger.warning("enrich_missing_metadata/2 is deprecated, use enrich_metadata/2 instead")
    enrich_metadata(user_name, opts)
  end

  # === PRIVATE: GRANULAR COUNTERS ===

  defp count_missing_genres(user_name) do
    query =
      from l in Listen,
        where: l.user_name == ^user_name,
        where:
          (fragment("json_extract(?, '$.genres') IS NULL", l.metadata) and
             fragment("json_extract(?, '$.genre') IS NULL", l.metadata)) or
            fragment(
              "(json_type(json_extract(?, '$.genres')) = 'array' AND json_array_length(json_extract(?, '$.genres')) = 0)",
              l.metadata,
              l.metadata
            ),
        select: count(l.id)

    Repo.one(query)
  end

  defp count_missing_year(user_name) do
    query =
      from l in Listen,
        where: l.user_name == ^user_name,
        where:
          fragment("json_extract(?, '$.year') IS NULL", l.metadata) and
            fragment("json_extract(?, '$.release_year') IS NULL", l.metadata) and
            fragment("json_extract(?, '$.mb_release_year') IS NULL", l.metadata),
        select: count(l.id)

    Repo.one(query)
  end

  defp count_missing_navidrome_id(user_name) do
    query =
      from l in Listen,
        where: l.user_name == ^user_name,
        where:
          fragment("json_extract(?, '$.navidrome_id') IS NULL", l.metadata) and
            fragment("json_extract(?, '$.coverArt') IS NULL", l.metadata) and
            fragment("json_extract(?, '$.navidrome_id') IS NULL", l.additional_info),
        select: count(l.id)

    Repo.one(query)
  end

  defp count_missing_any(user_name) do
    query =
      from l in Listen,
        where: l.user_name == ^user_name,
        where:
          # Missing genres
          ((fragment("json_extract(?, '$.genres') IS NULL", l.metadata) and
              fragment("json_extract(?, '$.genre') IS NULL", l.metadata)) or
             fragment(
               "(json_type(json_extract(?, '$.genres')) = 'array' AND json_array_length(json_extract(?, '$.genres')) = 0)",
               l.metadata,
               l.metadata
             )) or
            # Missing year
            (fragment("json_extract(?, '$.year') IS NULL", l.metadata) and
               fragment("json_extract(?, '$.release_year') IS NULL", l.metadata) and
               fragment("json_extract(?, '$.mb_release_year') IS NULL", l.metadata)) or
            # Missing navidrome_id
            (fragment("json_extract(?, '$.navidrome_id') IS NULL", l.metadata) and
               fragment("json_extract(?, '$.coverArt') IS NULL", l.metadata) and
               fragment("json_extract(?, '$.navidrome_id') IS NULL", l.additional_info)),
        select: count(l.id)

    Repo.one(query)
  end

  # === PRIVATE: GRANULAR GETTERS ===

  defp get_listens_missing_genres(user_name, limit) do
    query =
      from l in Listen,
        where: l.user_name == ^user_name,
        where:
          (fragment("json_extract(?, '$.genres') IS NULL", l.metadata) and
             fragment("json_extract(?, '$.genre') IS NULL", l.metadata)) or
            fragment(
              "(json_type(json_extract(?, '$.genres')) = 'array' AND json_array_length(json_extract(?, '$.genres')) = 0)",
              l.metadata,
              l.metadata
            ),
        order_by: [desc: l.listened_at],
        limit: ^limit

    Repo.all(query)
  end

  defp get_listens_missing_year(user_name, limit) do
    query =
      from l in Listen,
        where: l.user_name == ^user_name,
        where:
          fragment("json_extract(?, '$.year') IS NULL", l.metadata) and
            fragment("json_extract(?, '$.release_year') IS NULL", l.metadata) and
            fragment("json_extract(?, '$.mb_release_year') IS NULL", l.metadata),
        order_by: [desc: l.listened_at],
        limit: ^limit

    Repo.all(query)
  end

  defp get_listens_missing_navidrome_id(user_name, limit) do
    query =
      from l in Listen,
        where: l.user_name == ^user_name,
        where:
          fragment("json_extract(?, '$.navidrome_id') IS NULL", l.metadata) and
            fragment("json_extract(?, '$.coverArt') IS NULL", l.metadata) and
            fragment("json_extract(?, '$.navidrome_id') IS NULL", l.additional_info),
        order_by: [desc: l.listened_at],
        limit: ^limit

    Repo.all(query)
  end

  defp get_listens_needing_enrichment(user_name, limit) do
    query =
      from l in Listen,
        where: l.user_name == ^user_name,
        where:
          fragment("? = ?", l.metadata, "{}") or
            fragment("? = ?", l.metadata, "null") or
            l.metadata == "" or
            is_nil(l.metadata) or
            # Missing genres
            ((fragment("json_extract(?, '$.genres') IS NULL", l.metadata) and
                fragment("json_extract(?, '$.genre') IS NULL", l.metadata)) or
               fragment(
                 "(json_type(json_extract(?, '$.genres')) = 'array' AND json_array_length(json_extract(?, '$.genres')) = 0)",
                 l.metadata,
                 l.metadata
               )) or
            # Missing year
            (fragment("json_extract(?, '$.year') IS NULL", l.metadata) and
               fragment("json_extract(?, '$.release_year') IS NULL", l.metadata) and
               fragment("json_extract(?, '$.mb_release_year') IS NULL", l.metadata)) or
            # Missing navidrome_id
            (fragment("json_extract(?, '$.navidrome_id') IS NULL", l.metadata) and
               fragment("json_extract(?, '$.coverArt') IS NULL", l.metadata) and
               fragment("json_extract(?, '$.navidrome_id') IS NULL", l.additional_info)),
        order_by: [desc: l.listened_at],
        limit: ^limit

    Repo.all(query)
  end

  # === PUBLIC SINGLE LISTEN ENRICHMENT ===

  @doc """
  Enrich a single listen (used for live scrobbles):
  1. Primary: Direct Navidrome Subsonic API lookup (genres, year, bitrate, format, cover)
  2. Fallback: Album sibling inheritance from other tracks in local database
  """
  def enrich_single_listen(%Listen{} = listen) do
    case NavidromeIntegration.enrich_listen_from_navidrome(listen) do
      {:ok, updated_listen} ->
        {:ok, updated_listen}

      {:error, reason} ->
        Logger.info("⚠️ Navidrome direct lookup failed for #{listen.track_name}: #{inspect(reason)}, checking album siblings...")
        case inherit_from_album_sibling(listen) do
          {:ok, updated_listen} ->
            {:ok, updated_listen}

          {:error, sib_reason} ->
            Logger.debug("Album sibling inheritance failed for #{listen.track_name}: #{inspect(sib_reason)}")
            {:error, {:not_found, navidrome: reason, sibling: sib_reason}}
        end
    end
  end

  # === PRIVATE: BATCH PROCESSING ===

  defp process_batch(listens_with_index, field, total_count) do
    Enum.reduce(listens_with_index, %{processed: 0, enriched: 0, failed: 0, skipped: 0}, fn {listen, index}, acc ->
      case enrich_single_listen(listen, field, index, total_count) do
        {:ok, :enriched} ->
          %{acc | processed: acc.processed + 1, enriched: acc.enriched + 1}

        {:ok, :skipped} ->
          %{acc | processed: acc.processed + 1, skipped: acc.skipped + 1}

        {:ok, :not_found} ->
          %{acc | processed: acc.processed + 1, failed: acc.failed + 1}

        {:error, _reason} ->
          %{acc | processed: acc.processed + 1, failed: acc.failed + 1}
      end
    end)
  end

  defp enrich_single_listen(listen, field, index, total_count) do
    current_metadata = parse_metadata(listen.metadata)

    needs_enrichment =
      case field do
        :genres ->
          !has_genres?(current_metadata)

        :year ->
          !has_year?(current_metadata)

        :navidrome_id ->
          !has_navidrome_id?(current_metadata)

        :all ->
          !has_genres?(current_metadata) || !has_year?(current_metadata) ||
            !has_navidrome_id?(current_metadata)
      end

    if needs_enrichment do
      missing_fields = get_missing_fields(current_metadata)

      Logger.info(
        "[#{index}/#{total_count}] 🔍 #{listen.track_name} by #{listen.artist_name}\n" <>
          "   Missing: #{Enum.join(missing_fields, ", ")}"
      )

      # Step 1: Try Navidrome lookup
      case NavidromeIntegration.enrich_listen_from_navidrome(listen) do
        {:ok, updated_listen} ->
          updated_metadata = parse_metadata(updated_listen.metadata)
          added_fields = format_added_fields(current_metadata, updated_metadata)

          Logger.info(
            "   ✅ Enriched from Navidrome\n" <>
              "   Added: #{added_fields}"
          )

          {:ok, :enriched}

        {:error, reason} ->
          Logger.info("   ⚠️ Navidrome direct lookup failed: #{format_error(reason)}")

          # Step 2: Fallback to Album Sibling Inheritance (from other tracks of same album in user's DB)
          case inherit_from_album_sibling(listen) do
            {:ok, updated_listen} ->
              updated_metadata = parse_metadata(updated_listen.metadata)
              added_fields = format_added_fields(current_metadata, updated_metadata)

              Logger.info(
                "   ✅ Enriched from Album Sibling (local DB)\n" <>
                  "   Added: #{added_fields}"
              )

              {:ok, :enriched}

            {:error, sibling_reason} ->
              Logger.warning(
                "   ❌ Not found in Navidrome or Album Siblings\n" <>
                  "   Navidrome: #{format_error(reason)}\n" <>
                  "   Album Sibling: #{format_error(sibling_reason)}"
              )

              {:ok, :not_found}
          end
      end
    else
      Logger.info(
        "[#{index}/#{total_count}] ⊘ #{listen.track_name} by #{listen.artist_name} (already complete)"
      )

      {:ok, :skipped}
    end
  end

  # === PRIVATE: FIELD CHECKERS ===

  defp has_genres?(metadata) do
    (metadata["genres"] && length(metadata["genres"]) > 0) ||
      (metadata["genre"] && metadata["genre"] != "")
  end

  defp has_year?(metadata) do
    metadata["release_year"] || metadata["year"] || metadata["mb_release_year"]
  end

  defp has_navidrome_id?(metadata) do
    (metadata["navidrome_id"] && metadata["navidrome_id"] != "") ||
      (metadata["coverArt"] && metadata["coverArt"] != "")
  end

  defp get_missing_fields(metadata) do
    []
    |> then(&if has_genres?(metadata), do: &1, else: ["genres" | &1])
    |> then(&if has_year?(metadata), do: &1, else: ["year" | &1])
    |> then(&if has_navidrome_id?(metadata), do: &1, else: ["navidrome_id" | &1])
    |> Enum.reverse()
  end

  # === PRIVATE: FORMATTING HELPERS ===

  defp format_added_fields(old_metadata, new_metadata) do
    fields = []

    fields =
      if !has_genres?(old_metadata) && has_genres?(new_metadata) do
        genres = new_metadata["genres"] || [new_metadata["genre"]]
        ["genres=#{inspect(genres)}" | fields]
      else
        fields
      end

    fields =
      if !has_year?(old_metadata) && has_year?(new_metadata) do
        year = new_metadata["year"] || new_metadata["release_year"] || new_metadata["mb_release_year"]
        ["year=#{year}" | fields]
      else
        fields
      end

    fields =
      if !has_navidrome_id?(old_metadata) && has_navidrome_id?(new_metadata) do
        id = new_metadata["navidrome_id"] || new_metadata["coverArt"]
        ["navidrome_id=#{id}" | fields]
      else
        fields
      end

    if Enum.empty?(fields) do
      "none (metadata unchanged)"
    else
      Enum.join(Enum.reverse(fields), ", ")
    end
  end

  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)

  # === METADATA PARSING ===

  defp parse_metadata(nil), do: %{}
  defp parse_metadata(""), do: %{}
  defp parse_metadata("{}"), do: %{}

  defp parse_metadata(metadata_str) when is_binary(metadata_str) do
    case Jason.decode(metadata_str) do
      {:ok, map} -> map
      {:error, _} -> %{}
    end
  end

  defp parse_metadata(map) when is_map(map), do: map

  # === ALBUM SIBLING INHERITANCE ===

  @doc """
  Inherits metadata from other tracks of the same album already stored in the local database.
  """
  def inherit_from_album_sibling(%Listen{release_name: album} = listen)
      when is_binary(album) and album != "" do
    # Search other listens from same album that have metadata (try same artist first, or any from same album)
    artist = listen.artist_name || ""

    sibling_query =
      from l in Listen,
        where: l.id != ^listen.id and l.user_name == ^listen.user_name,
        where: l.release_name == ^album,
        where:
          not is_nil(l.metadata) and l.metadata != "{}" and l.metadata != "null" and l.metadata != "",
        order_by: [desc: l.id]

    siblings = Repo.all(sibling_query)

    # Prioritize siblings with same artist if possible, else any sibling on this album
    sorted_siblings =
      Enum.sort_by(siblings, fn s ->
        if artist != "" and s.artist_name == artist, do: 0, else: 1
      end)

    # Find the best sibling that has genres, year, navidrome_id, or coverArt
    best_donor =
      Enum.find(sorted_siblings, fn s ->
        meta = parse_metadata(s.metadata)
        has_genres?(meta) or has_year?(meta) or has_navidrome_id?(meta)
      end)

    if best_donor do
      donor_meta = parse_metadata(best_donor.metadata)
      donor_info = best_donor.additional_info || %{}

      fresh_listen = Repo.get!(Listen, listen.id)
      current_meta = parse_metadata(fresh_listen.metadata)
      current_info = fresh_listen.additional_info || %{}

      # Inherit fields only if current listen does not have them
      inherited_genres =
        if !has_genres?(current_meta), do: donor_meta["genres"] || [donor_meta["genre"]], else: nil

      inherited_year =
        if !has_year?(current_meta),
          do: donor_meta["year"] || donor_meta["release_year"] || donor_meta["mb_release_year"],
          else: nil

      inherited_nav_id =
        if !has_navidrome_id?(current_meta),
          do: donor_meta["navidrome_id"] || donor_meta["coverArt"] || donor_info["navidrome_id"],
          else: nil

      inherited_cover_art =
        if !has_navidrome_id?(current_meta),
          do: donor_meta["coverArt"] || donor_info["coverArt"],
          else: nil

      inherited_bitrate =
        if is_nil(current_info["originalBitRate"]),
          do: donor_info["originalBitRate"] || donor_meta["bitrate"],
          else: nil

      inherited_format =
        if is_nil(current_info["originalFormat"]),
          do: donor_info["originalFormat"] || donor_meta["format"],
          else: nil

      inherited_codec =
        if is_nil(current_info["originalCodec"]),
          do: donor_info["originalCodec"] || donor_meta["codec"],
          else: nil

      inherited_sampling_rate =
        if is_nil(current_info["originalSamplingRate"]),
          do: donor_info["originalSamplingRate"] || donor_meta["samplingRate"],
          else: nil

      inherited_bit_depth =
        if is_nil(current_info["originalBitDepth"]),
          do: donor_info["originalBitDepth"] || donor_meta["bitDepth"],
          else: nil

      inherited_channel_count =
        if is_nil(current_info["originalChannelCount"]),
          do: donor_info["originalChannelCount"] || donor_meta["channelCount"],
          else: nil

      inherited_content_type =
        if is_nil(current_info["originalContentType"]),
          do: donor_info["originalContentType"] || donor_meta["contentType"],
          else: nil

      new_meta =
        current_meta
        |> maybe_put_field("genres", inherited_genres)
        |> maybe_put_field("year", inherited_year)
        |> maybe_put_field("release_year", inherited_year)
        |> maybe_put_field("navidrome_id", inherited_nav_id)
        |> maybe_put_field("coverArt", inherited_cover_art)
        |> maybe_put_field("bitrate", inherited_bitrate)
        |> maybe_put_field("format", inherited_format)
        |> maybe_put_field("codec", inherited_codec)
        |> maybe_put_field("samplingRate", inherited_sampling_rate)
        |> maybe_put_field("bitDepth", inherited_bit_depth)
        |> maybe_put_field("channelCount", inherited_channel_count)
        |> maybe_put_field("contentType", inherited_content_type)
        |> Map.put("source", "album_sibling")

      new_info =
        current_info
        |> maybe_put_field("navidrome_id", inherited_nav_id)
        |> maybe_put_field("coverArt", inherited_cover_art)
        |> maybe_put_field("originalBitRate", inherited_bitrate)
        |> maybe_put_field("originalFormat", inherited_format)
        |> maybe_put_field("originalCodec", inherited_codec)
        |> maybe_put_field("originalSamplingRate", inherited_sampling_rate)
        |> maybe_put_field("originalBitDepth", inherited_bit_depth)
        |> maybe_put_field("originalChannelCount", inherited_channel_count)
        |> maybe_put_field("originalContentType", inherited_content_type)

      changeset =
        fresh_listen
        |> Ecto.Changeset.change(%{
          metadata: Jason.encode!(new_meta),
          additional_info: new_info
        })

      case Repo.update(changeset) do
        {:ok, updated_listen} ->
          try do
            AppApiWeb.Endpoint.broadcast!("scrobbles:#{listen.user_name}", "listen_enriched", %{
              listen_id: updated_listen.id,
              track_name: updated_listen.track_name,
              artist_name: updated_listen.artist_name
            })
          rescue
            _ -> :ok
          end

          {:ok, updated_listen}

        {:error, _} ->
          {:error, :sibling_update_failed}
      end
    else
      {:error, :no_sibling_with_metadata}
    end
  end

  def inherit_from_album_sibling(_), do: {:error, :missing_album}

  defp maybe_put_field(map, _key, nil), do: map
  defp maybe_put_field(map, _key, []), do: map
  defp maybe_put_field(map, key, val), do: Map.put(map, key, val)
end
