defmodule Garrulus.Reader.WorkerTest do
  use Garrulus.DataCase

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  import Garrulus.ReaderFixtures

  alias Garrulus.Reader
  alias Garrulus.Reader.Worker

  @rss """
  <?xml version="1.0" encoding="UTF-8"?>
  <rss version="2.0">
    <channel>
      <title>Test Feed</title>
      <link>http://example.com/</link>
      <description>a feed</description>
      <item>
        <title>First Post</title>
        <link>http://example.com/1</link>
        <guid>http://example.com/1</guid>
        <description>hello</description>
      </item>
    </channel>
  </rss>
  """

  @old_modified "Fri, 01 Jan 2027 10:00:00 GMT"
  @new_modified "Sat, 02 Jan 2027 11:00:00 GMT"
  @default_headers [{"ETag", "\"new etag\""}, {"Last-Modified", @new_modified}]

  # serves the same canned response to every request on a random local port
  # and sends the requests it received to the test process
  defp serve(status_line, body, headers) do
    test_pid = self()

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)

    start_supervised!(
      {Task, fn -> accept_loop(listener, test_pid, status_line, body, headers) end},
      id: port
    )

    "http://127.0.0.1:#{port}/feed"
  end

  defp accept_loop(listener, test_pid, status_line, body, headers) do
    {:ok, socket} = :gen_tcp.accept(listener)
    {:ok, request} = :gen_tcp.recv(socket, 0)
    send(test_pid, {:request, request})

    :gen_tcp.send(socket, [
      "HTTP/1.1 #{status_line}\r\n",
      Enum.map(headers, fn {k, v} -> "#{k}: #{v}\r\n" end),
      "Content-Length: #{byte_size(body)}\r\n",
      "Connection: close\r\n\r\n",
      body
    ])

    :gen_tcp.close(socket)
    accept_loop(listener, test_pid, status_line, body, headers)
  end

  defp fetch(status_line, body, opts \\ []) do
    url = serve(status_line, body, Keyword.get(opts, :headers, @default_headers))

    feed =
      %{url: url, backoff: 2, etag: "\"old etag\"", last_modified: @old_modified}
      |> Map.merge(Keyword.get(opts, :feed, %{}))
      |> feed_fixture()

    capture_io(fn -> Worker.run(feed, 0) end)
    [log] = Reader.list_fetchlogs()
    {Reader.get_feed!(feed.id), log}
  end

  defp request_headers() do
    assert_received {:request, request}
    [_request_line | lines] = String.split(request, "\r\n", trim: true)

    Map.new(lines, fn line ->
      [k, v] = String.split(line, ": ", parts: 2)
      {String.downcase(k), v}
    end)
  end

  defp minutes_ago(minutes) do
    NaiveDateTime.utc_now(:second) |> NaiveDateTime.add(-minutes, :minute)
  end

  test "skips a feed fetched less than 30 minutes ago" do
    last_fetched = minutes_ago(29)
    {feed, log} = fetch("200 OK", @rss, feed: %{last_fetched: last_fetched})

    refute_received {:request, _}
    assert %{status: :skipped, new_entries: 0} = log

    # due again once the 30 minutes are up, but otherwise unchanged
    assert feed.next_fetch == NaiveDateTime.add(last_fetched, 30, :minute)
    assert feed.last_fetched == last_fetched
    assert feed.last_failed == ~N[2023-02-20 12:03:00]
    assert feed.backoff == 2
  end

  test "fetches a feed last fetched more than 30 minutes ago" do
    {_feed, log} = fetch("200 OK", @rss, feed: %{last_fetched: minutes_ago(31)})

    assert_received {:request, _}
    assert log.status == :ok
  end

  test "sends the stored validators back unchanged" do
    fetch("304 Not Modified", "", feed: %{etag: "W/\"weak\""})
    headers = request_headers()

    assert headers["if-none-match"] == "W/\"weak\""
    assert headers["if-modified-since"] == @old_modified
    refute Map.has_key?(headers, "etag")
  end

  test "identifies itself with a user agent" do
    fetch("200 OK", @rss)

    assert request_headers()["user-agent"] == "Garrulus (+https://github.com/thraxil/garrulus)"
  end

  test "makes an unconditional request when there are no validators" do
    fetch("200 OK", @rss, feed: %{etag: nil, last_modified: nil})
    headers = request_headers()

    refute Map.has_key?(headers, "if-none-match")
    refute Map.has_key?(headers, "if-modified-since")
  end

  test "response header names are case-insensitive" do
    {feed, _log} =
      fetch("200 OK", @rss, headers: [{"etag", "\"abc\""}, {"LAST-MODIFIED", @new_modified}])

    assert feed.etag == "\"abc\""
    assert feed.last_modified == @new_modified
  end

  test "validators missing from the response are cleared" do
    {feed, log} = fetch("200 OK", @rss, headers: [])

    assert feed.etag == nil
    assert feed.last_modified == nil
    assert feed.backoff == 0
    assert log.status == :ok
  end

  test "an etag too long to store is ignored" do
    {feed, log} = fetch("200 OK", @rss, headers: [{"ETag", String.duplicate("a", 256)}])

    assert feed.etag == nil
    assert log.status == :ok
  end

  test "200 parses the feed and stores the validators" do
    {feed, log} = fetch("200 OK", @rss)

    assert [%{title: "First Post"}] = Reader.list_entries()
    assert feed.etag == "\"new etag\""
    assert feed.last_modified == @new_modified
    assert feed.backoff == 0
    assert %{status: :ok, response_status_code: 200, new_entries: 1} = log
  end

  test "200 with an unparseable body is a failure" do
    {feed, log} = fetch("200 OK", "not a feed")

    # storing the new validators would turn the next fetch into a 304
    assert feed.etag == "\"old etag\""
    assert feed.last_modified == @old_modified
    assert feed.backoff == 3
    assert %{status: :failed, response_status_code: 200} = log
  end

  test "entries that can't be saved trigger a backoff but don't block the others" do
    # two existing entries with the same guid make the lookup raise
    other = feed_fixture()
    for _ <- 1..2, do: entry_fixture(%{feed_id: other.id, guid: "duplicate"})

    rss = """
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0">
      <channel>
        <title>Test Feed</title>
        <link>http://example.com/</link>
        <description>a feed</description>
        <item><title>Good 1</title><link>http://example.com/1</link></item>
        <item><title>No link</title></item>
        <item><title>Dup</title><link>http://example.com/2</link><guid>duplicate</guid></item>
        <item><title>Good 2</title><link>http://example.com/3</link></item>
      </channel>
    </rss>
    """

    {{feed, log}, logged} = with_log(fn -> fetch("200 OK", rss) end)

    assert ["Good 1", "Good 2"] =
             feed |> Reader.list_feed_entries() |> Enum.map(& &1.title) |> Enum.sort()

    assert %{status: :failed, response_status_code: 200, new_entries: 2} = log
    assert feed.backoff == 3
    assert NaiveDateTime.after?(feed.next_fetch, NaiveDateTime.utc_now())
    # otherwise the retry would get a 304
    assert feed.etag == "\"old etag\""
    assert feed.last_modified == @old_modified
    assert logged =~ "error saving entry for feed #{feed.id}"
  end

  test "parses atom feeds" do
    atom = """
    <?xml version="1.0" encoding="UTF-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom">
      <title>Test Feed</title>
      <id>http://example.com/</id>
      <updated>2027-01-01T10:00:00Z</updated>
      <entry>
        <title>Atom Post</title>
        <id>http://example.com/1</id>
        <link href="http://example.com/1"/>
        <updated>2027-01-01T10:00:00Z</updated>
        <author><name>Someone</name></author>
        <content>hello</content>
      </entry>
    </feed>
    """

    {feed, log} = fetch("200 OK", atom)

    assert [%{title: "Atom Post", author: "Someone", published: ~N[2027-01-01 10:00:00]}] =
             Reader.list_feed_entries(feed)

    assert %{status: :ok, new_entries: 1} = log
  end

  test "304 is a success with no new entries" do
    {feed, log} = fetch("304 Not Modified", "")

    assert feed.etag == "\"old etag\""
    assert feed.backoff == 0
    assert %{status: :ok, response_status_code: 304, new_entries: 0} = log
  end

  for status_line <- [
        "301 Moved Permanently",
        "302 Found",
        "307 Temporary Redirect",
        "308 Permanent Redirect"
      ] do
    test "follows a #{status_line} redirect" do
      target = serve("200 OK", @rss, @default_headers)
      {feed, log} = fetch(unquote(status_line), "", headers: [{"Location", target}])

      assert [%{title: "First Post"}] = Reader.list_entries()
      assert %{status: :ok, response_status_code: 200, new_entries: 1} = log
      assert feed.backoff == 0
      # validators come from the final response
      assert feed.etag == "\"new etag\""
      # the feed keeps the url that it was added with
      refute feed.url == target

      # validators are sent to the final url too
      assert request_headers()["if-none-match"] == "\"old etag\""
      assert request_headers()["if-none-match"] == "\"old etag\""
    end
  end

  test "a 304 after a redirect is a success" do
    target = serve("304 Not Modified", "", [])
    {feed, log} = fetch("301 Moved Permanently", "", headers: [{"Location", target}])

    assert %{status: :ok, response_status_code: 304} = log
    assert feed.etag == "\"old etag\""
  end

  test "follows a relative redirect, but gives up on a redirect loop" do
    {feed, log} = fetch("302 Found", "", headers: [{"Location", "/elsewhere"}])

    assert_received {:request, "GET /feed " <> _}
    for _ <- 1..5, do: assert_received({:request, "GET /elsewhere " <> _})
    refute_received {:request, _}

    assert log.status == :failed
    assert feed.backoff == 3
  end

  for {code, status_line} <- [
        # no Location header, so there's nowhere to go
        {301, "301 Moved Permanently"},
        {404, "404 Not Found"},
        {410, "410 Gone"},
        {500, "500 Internal Server Error"}
      ] do
    test "#{code} is a failure and the body is not parsed" do
      # a valid feed in the body makes sure that we really don't parse it
      {feed, log} = fetch(unquote(status_line), @rss)

      assert Reader.list_entries() == []
      assert feed.etag == "\"old etag\""
      assert feed.backoff == 3
      assert %{status: :failed, response_status_code: unquote(code), new_entries: 0} = log

      # hackney discards the bodies of redirects
      expected_body = if unquote(code) == 301, do: "", else: @rss
      assert log.response_body == expected_body
    end
  end
end
