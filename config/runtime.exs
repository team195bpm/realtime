import Config

if config_env() == :prod do
  mnesia_dir = System.get_env("MNESIA_DIR") || "/var/lib/event_tracker/mnesia"
  # Mnesia requires a charlist
  config :mnesia, dir: String.to_charlist(mnesia_dir)

  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise "environment variable SECRET_KEY_BASE is missing"

  host = System.get_env("PHX_HOST") || "realtime.team195bpm.com"
  port = String.to_integer(System.get_env("PORT") || "4000")

  config :event_tracker, EventTracker.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    # Bind to localhost only since Caddy reverse-proxies to localhost:4000
    http: [ip: {127, 0, 0, 1}, port: port],
    secret_key_base: secret_key_base,
    server: true
end
