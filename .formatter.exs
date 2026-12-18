# Used by "mix format"
[
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"],
  # Nested projects also support running `mix format` independently.
  subdirectories: ["sandboxd", "packages/crowd_control_gce"]
]
