# One secret for the suite, including both endpoints of the loopback SSH tests.
Application.put_env(:crowd_control, :sandboxd_secret, :crypto.strong_rand_bytes(32))

# The :gce lifecycle test creates a billable VM. See gce_test.exs before opting in.
ExUnit.start(exclude: [:gce])
