import Config

# Register the Repo so Mix tasks (mix ecto.create, mix ecto.migrate) can
# discover it. The actual database path is configured at runtime in
# Portal.Repo.init/2 via the MOB_DATA_DIR environment variable.
config :portal, ecto_repos: [Portal.Repo]

# Wire the Repo into Mob.ScreenState so screens using `vsn:` get automatic
# state persistence. Remove this line to disable screen state persistence.
config :mob, :repo, Portal.Repo

# Host tests keep the secure store's files in the project's tmp/, not in the
# app's data dir.
if config_env() == :test do
  config :mob_secure_store, dir: Path.expand("../tmp/secure_store", __DIR__)
end
