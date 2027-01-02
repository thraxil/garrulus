# Garrulus

Garrulus is an RSS and Atom feed reader.

## For site owners

If you found this page through your server logs, Garrulus is fetching a feed
from your site because someone has subscribed to it. Its requests have this user agent:

    Garrulus (+https://github.com/thraxil/garrulus)

It is meant to be well behaved. It should:

  * fetch each feed about once an hour
  * send `If-None-Match` and `If-Modified-Since` when your server provides an
    `ETag` or `Last-Modified`, so that it only downloads feeds that have changed
  * back off when a fetch fails, down to about once every two days

If you see it doing anything incorrect or rude, please
[file an issue](https://github.com/thraxil/garrulus/issues/new). It helps to
include the feed's URL, what you saw, and a few lines from your logs with the
times of the requests.

## Development

To start your Phoenix server:

  * Install dependencies with `mix deps.get`
  * Create and migrate your database with `mix ecto.setup`
  * Start Phoenix endpoint with `mix phx.server` or inside IEx with `iex -S mix phx.server`

Now you can visit [`localhost:4000`](http://localhost:4000) from your browser.

Ready to run in production? Please [check our deployment guides](https://hexdocs.pm/phoenix/deployment.html).

## Learn more

  * Official website: https://www.phoenixframework.org/
  * Guides: https://hexdocs.pm/phoenix/overview.html
  * Docs: https://hexdocs.pm/phoenix
  * Forum: https://elixirforum.com/c/phoenix-forum
  * Source: https://github.com/phoenixframework/phoenix
