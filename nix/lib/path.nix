# Content-addressed single-file / single-directory path slicers for Nix Flakes.
#
# In a Flake, interpolating `${root}/foo` copies the entire repository tree into
# the derivation input hash, causing edits to unrelated files to trigger rebuilds.
# `builtins.path` hashes ONLY the referenced file or directory.
{
  file = p: builtins.path { path = p; name = baseNameOf p; };
  dir = name: p: builtins.path { path = p; inherit name; };
}
