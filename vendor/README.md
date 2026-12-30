# Vendored Zig packages

`build.zig` uses translate-c to turn the headers of the C libraries into Zig
modules, and translate-c uses arocc to parse them. Both are developed on
Codeberg, and a build that could not reach it failed, so copies are kept here.

| Directory | Source | Commit | Zig package hash |
| --- | --- | --- | --- |
| `translate-c` | <https://codeberg.org/ziglang/translate-c>, branch `zig-0.17.x` | `cfac21f3199b2b02ce3fd7db652aa456421fe4ab` | `translate_c-2.0.2-Q_BUWvBNBwDnyehSiuAJmdFcMYHYGA-Jc3KiYdrV2Dqx` |
| `arocc` | <https://codeberg.org/ziglang/arocc>, branch `zig-0.17.x` | `630d99ed60fe61ccabe721f1af60881f8b2adde3` | `aro-0.0.0-JSD1QvCRNwC2O1Jkop9TO6sXb1U1vhrH8FnYK1VdEMKn` |

They hold the files Zig's package manager keeps for each package. The only
change is in `translate-c/build.zig.zon`, where the `aro` dependency is the
path `../arocc` instead of a URL and hash.

To update them, usually for a new Zig version:

1. Run `zig fetch "git+https://codeberg.org/ziglang/translate-c?ref=<branch>#<commit>"`
   and replace `translate-c` with the package it fetches.
2. Do the same for the `aro` commit named in the new
   `translate-c/build.zig.zon`, replacing `arocc`.
3. Point `aro` at `../arocc` again, and update the table.
