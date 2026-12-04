# No test pushes through the real relay: those that use one start their own.
System.put_env("PORTAL_PUSH_RELAY", "off")
ExUnit.start()
