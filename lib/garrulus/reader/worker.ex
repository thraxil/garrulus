defmodule Garrulus.Reader.Worker do
  require Logger

  alias Garrulus.Reader

  @user_agent "Garrulus (+https://github.com/thraxil/garrulus)"
  # minutes
  @min_interval 30
  # milliseconds
  @max_jitter 60 * 1000

  def fetch_feed(feed) do
    Task.start(fn -> run(feed) end)
  end

  # both values are sent back exactly as the server gave them to us
  defp add_etag(headers, nil), do: headers
  defp add_etag(headers, etag), do: [{"If-None-Match", etag} | headers]

  defp add_ims(headers, nil), do: headers
  defp add_ims(headers, modified), do: [{"If-Modified-Since", modified} | headers]

  @doc false
  # public so that it can be tested without the jitter
  def run(feed, max_jitter \\ @max_jitter) do
    IO.puts("fetching feed #{feed.title}")

    if recently_fetched?(feed) do
      skip(feed)
    else
      # jitter for up to a minute
      :timer.sleep(:rand.uniform(max_jitter + 1) - 1)

      {:ok, feed, %{}}
      |> fetch_url
      |> parse_feed_data
      |> schedule_next_fetch
    end
  end

  # sanity check: don't refetch if last fetched less than 30 min ago
  defp recently_fetched?(feed) do
    cutoff = NaiveDateTime.utc_now() |> NaiveDateTime.add(-@min_interval, :minute)
    NaiveDateTime.after?(feed.last_fetched, cutoff)
  end

  # A skip isn't a failure, so leave everything else about the feed alone.
  # Just make it due again as soon as it's allowed to be fetched.
  defp skip(feed) do
    Reader.update_feed(feed, %{
      next_fetch: NaiveDateTime.add(feed.last_fetched, @min_interval, :minute)
    })

    Reader.log_fetch(feed, :skipped, 200, "", 0)
  end

  def fetch_url({:ok, feed, log}) do
    url = feed.url
    IO.puts("fetching #{url}")
    headers = [{"User-Agent", @user_agent}] |> add_etag(feed.etag) |> add_ims(feed.last_modified)
    options = [recv_timeout: 10000, follow_redirect: true, max_redirect: 5]
    now = DateTime.utc_now()

    case HTTPoison.get(url, headers, options) do
      {:ok, r} ->
        log =
          Map.merge(log, %{
            :response_status_code => r.status_code,
            :response_body => r.body
          })

        handle_response(feed, r, log, now)

      _ ->
        IO.puts("error fetching #{url}")
        {:error, feed, nil, Map.merge(log, %{:status => :failed})}
    end
  end

  defp handle_response(feed, %{status_code: code} = r, log, now) when code in 200..299 do
    Garrulus.Reader.update_feed(feed, %{last_fetched: now})

    {:ok, feed, r, Map.merge(log, %{:status => :ok})}
  end

  # feed hasn't changed. successful, but there's no body to parse
  defp handle_response(feed, %{status_code: 304} = r, log, _now) do
    {:not_modified, feed, r, Map.merge(log, %{:status => :ok})}
  end

  # anything else isn't a feed, so don't try to parse it
  defp handle_response(feed, %{status_code: code} = r, log, _now) do
    IO.puts("got status #{code} fetching #{feed.url}")
    {:error, feed, r, Map.merge(log, %{:status => :failed})}
  end

  defp parse_feed_data({:error, feed, _r, log}), do: {:error, feed, log}
  defp parse_feed_data({:not_modified, feed, _r, log}), do: {:ok, feed, log}

  defp parse_feed_data({:ok, feed, r, log}) do
    case FastRSS.parse_rss(r.body) do
      {:ok, map_of_rss} ->
        # TODO: update feed attributes if those have changed
        map_of_rss["items"] |> save_entries(&rss_attrs/1, feed, log) |> store_validators(r)

      {:error, _reason} ->
        case FastRSS.parse_atom(r.body) do
          {:ok, map_of_atom} ->
            # TODO: update feed attributes if those have changed
            map_of_atom["entries"]
            |> save_entries(&atom_attrs/1, feed, log)
            |> store_validators(r)

          {:error, reason} ->
            IO.puts("not Atom either")
            IO.puts(reason)
            {:error, feed, Map.merge(log, %{:status => :failed})}
        end
    end
  end

  # Saves as many of the entries as possible. If any of them can't be saved, the
  # fetch counts as a failure so that we back off instead of hammering the site.
  defp save_entries(entries, to_attrs, feed, log) do
    results = Enum.map(entries, fn entry -> save_entry(entry, to_attrs, feed) end)
    log = Map.merge(log, %{new_entries: Enum.sum(for {:ok, cnt} <- results, do: cnt)})

    if :error in results do
      {:error, feed, Map.merge(log, %{:status => :failed})}
    else
      {:ok, feed, log}
    end
  end

  defp save_entry(entry, to_attrs, feed) do
    attrs = entry |> to_attrs.() |> Map.put(:feed_id, feed.id)
    {:ok, _, cnt} = Reader.create_entry_if_not_exists(attrs)
    {:ok, cnt}
  rescue
    e ->
      Logger.error(
        "error saving entry for feed #{feed.id} (#{feed.url}): " <>
          Exception.format(:error, e, __STACKTRACE__)
      )

      :error
  end

  # Only do this if all the entries were saved. Otherwise, the next fetch
  # would get a 304 for content that we never managed to process.
  #
  # Values missing from the response are cleared, since the old ones
  # no longer describe the current version of the feed.
  defp store_validators({:error, feed, log}, _r), do: {:error, feed, log}

  defp store_validators({:ok, feed, log}, r) do
    Garrulus.Reader.update_feed(feed, %{
      etag: get_validator(r.headers, "etag"),
      last_modified: get_validator(r.headers, "last-modified")
    })

    {:ok, feed, log}
  end

  # header names are case-insensitive
  defp get_validator(headers, name) do
    Enum.find_value(headers, fn {k, v} ->
      # ignore anything that won't fit in the database column
      if String.downcase(k) == name and byte_size(v) in 1..255, do: v
    end)
  end

  defp parse_pub_date(nil), do: DateTime.utc_now()

  defp parse_pub_date(pub_date) do
    case DateTime.from_iso8601(pub_date) do
      {:ok, dt} ->
        dt

      {:error, _reason} ->
        case Timex.parse(pub_date, "{RFC1123}") do
          {:ok, dt} ->
            dt

          {:error, _reason} ->
            DateTime.utc_now()
        end
    end
  end

  defp extract_guid(%{"permalink" => _permalink, "value" => guid}), do: guid

  defp extract_guid(guid), do: guid

  defp rss_attrs(entry) do
    link = String.slice(entry["link"], 0..254)

    %{
      title: String.slice(entry["title"] || "no title", 0..254),
      link: link,
      published: parse_pub_date(entry["pub_date"]),
      guid: String.slice(extract_guid(entry["guid"]) || link, 0..254),
      author: String.slice(entry["author"] || "no author", 0..254),
      description: entry["description"] || ""
    }
  end

  defp atom_attrs(entry) do
    %{
      title: String.slice(entry["title"]["value"], 0..254) || "no title",
      link: String.slice(Enum.at(entry["links"], 0)["href"], 0..254),
      published: entry["updated"],
      guid: String.slice(entry["id"], 0..254),
      author: String.slice(Enum.at(entry["authors"], 0)["name"] || "no author", 0..254),
      description: entry["content"]["value"] || ""
    }
  end

  defp schedule_next_fetch({:error, feed, log}) do
    # hours. max out at about two days.
    backoff_schedule = [1, 2, 5, 10, 20, 50]
    backoff = min(feed.backoff, length(backoff_schedule) - 1)

    now = DateTime.utc_now()
    next_fetch = Timex.shift(now, hours: Enum.at(backoff_schedule, backoff))
    jitter = :rand.uniform(60) - 30
    next_fetch = Timex.shift(next_fetch, minutes: jitter)

    new_backoff = min(feed.backoff + 1, length(backoff_schedule) - 1)

    Garrulus.Reader.update_feed(feed, %{
      last_fetched: now,
      next_fetch: next_fetch,
      last_failed: now,
      backoff: new_backoff
    })

    Garrulus.Reader.log_fetch(
      feed,
      Map.get(log, :status, :failed),
      Map.get(log, :response_status_code, 200),
      Map.get(log, :response_body, ""),
      Map.get(log, :new_entries, 0)
    )
  end

  defp schedule_next_fetch({:ok, feed, log}) do
    now = DateTime.utc_now()
    next_fetch = Timex.shift(now, hours: 1)
    jitter = :rand.uniform(60) - 30
    next_fetch = Timex.shift(next_fetch, minutes: jitter)

    Garrulus.Reader.update_feed(feed, %{last_fetched: now, next_fetch: next_fetch, backoff: 0})

    Garrulus.Reader.log_fetch(
      feed,
      Map.get(log, :status, :ok),
      Map.get(log, :response_status_code, 200),
      Map.get(log, :response_body, ""),
      Map.get(log, :new_entries, 0)
    )
  end
end
