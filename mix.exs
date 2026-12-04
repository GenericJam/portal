defmodule Portal.MixProject do
  use Mix.Project

  def project do
    [
      app: :portal,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: false,
      deps: deps(),
      elixirc_paths: elixirc_paths(Mix.env()),
      aliases: aliases(),
      erlc_paths: ["src"],
      erlc_options: [:debug_info]
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      {:mob, "~> 0.9.33"},
      {:mob_dev, "~> 0.7.32", only: :dev, runtime: false},
      # mix mob.icon needs it to render the app icon (Mac only).
      {:image, "~> 0.54", only: :dev, runtime: false},
      {:ecto_sqlite3, "~> 0.18"},
      # The WebSocket to omp's Collab relay (Portal.Collab.Socket).
      {:websockex, "~> 0.5.1"},
      # Mozilla CA bundle: Android has no system CA store the BEAM can find
      # (Portal.Certs).
      {:castore, "~> 1.0"},
      # Keychain / EncryptedSharedPreferences: the Mac pairings and session
      # links (Portal.SecureStore). A mob plugin (mob.exs).
      {:mob_secure_store, "~> 0.1.0"},
      # Scans the pairing QR `mix portal.pair` shows on the Mac. A mob plugin.
      {:mob_scanner, "~> 0.1.8"},
      # The camera permission mob_scanner needs. A mob plugin.
      {:mob_camera, "~> 0.2.0"},
      # Local notifications and the push token (FCM / APNs). A mob plugin.
      {:mob_notify, "~> 0.3.0"},
      # The screen lock confirms a pairing. A mob plugin.
      {:mob_biometric, "~> 0.2.0"},
      # The Mac host sends pushes to paired phones through FCM and APNs (Mac
      # only: never shipped to the phone).
      {:mob_push, "~> 0.2.4", only: [:dev, :test]},
      # The localhost relay the tests stand in for my.omp.sh with (mob_dev uses it in dev).
      {:bandit, "~> 1.6", only: [:dev, :test]},
      # Code quality — Credo + ex_slop (catches AI-generated patterns
      # like blanket rescue, narrator docs, redundant Enum chains, etc).
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:ex_slop, "~> 0.4.2", only: [:dev, :test], runtime: false}
    ]
  end

  # Shorthands for the common mob workflows — `mix deploy` is `mix mob.deploy`,
  # etc. Extra args pass through to the underlying task, so `mix deploy
  # --device <udid>` works as expected.
  defp aliases do
    [
      connect: ["mob.connect"],
      deploy: ["mob.deploy"],
      watch: ["mob.watch"],
      icon: ["mob.icon"],
      ios: ["mob.deploy --ios"],
      "ios.native": ["mob.deploy --native --ios"],
      android: ["mob.deploy --android"],
      "android.native": ["mob.deploy --native --android"]
    ]
  end
end
