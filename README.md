# zust
zust shows what takes up space on a disk, as a tree of the largest files and directories.

It is a rewrite of [dust](https://github.com/bootandy/dust) in Zig. It takes the same options
and prints the same output, in less time. It runs on macOS and Linux.

    $ zust -d 1 -n 9 lib
    592Ki   ┌── libcxxabi  │█                                         │   0%
    812Ki   ├── libunwind  │█                                         │   0%
    968Ki   ├── compiler_rt│█                                         │   0%
    3.6Mi   ├── libtsan    │█                                         │   2%
    8.0Mi   ├── compiler   │██                                        │   4%
     12Mi   ├── libcxx     │███                                       │   5%
     13Mi   ├── include    │███                                       │   6%
     17Mi   ├── std        │████                                      │   8%
    170Mi   ├── libc       │███████████████████████████████           │  75%
    228Mi ┌─┴ lib          │█████████████████████████████████████████ │ 100%

## Install

    brew tap pierrelgol/tap
    brew trust --formula pierrelgol/tap/zust
    brew install zust

Homebrew 7 asks for the `trust` line before it installs from a tap that is not its own.

## Build

Requires Zig 0.17.1.

    zig build -Doptimize=ReleaseFast
    zig build test

The program is `zig-out/bin/zust`.

## Use

    zust                       the current directory
    zust -d 2 ~/src /var       two levels below each path
    zust -n 50 -r              the 50 largest entries, largest first
    zust -F -e '\.log$'        only files whose path matches a regex
    zust -X target -X .git     leave directories out
    zust -s                    file lengths instead of allocated blocks
    zust -f                    number of files instead of sizes
    zust -t                    totals per file extension
    zust -j                    JSON

`zust --help` lists every option. Settings are read from the same files as dust:
`~/.dust.toml`, then `~/.config/dust/config.toml`.

## Speed

Median of 12 runs in milliseconds, with the files already in the system cache, against
dust 1.2.8.

MacBook with an M5 Max, 18 cores:

| command                        | files   | dust | zust |
|--------------------------------|---------|------|------|
| `zust /usr`                    | 18 000  | 82   | 20   |
| `zust /opt/homebrew`           | 94 000  | 157  | 105  |
| `zust ~/src`                   | 321 000 | 1450 | 409  |
| `zust -t /opt/homebrew`        | 94 000  | 388  | 117  |
| `zust -j /opt/homebrew`        | 94 000  | 404  | 155  |
| `zust -L /opt/homebrew`        | 94 000  | 686  | 133  |
| `zust -e '\.py$' /opt/homebrew` | 94 000  | 136  | 106  |

Linux on ext4, 20 ARM cores:

| command                 | files   | dust | zust |
|-------------------------|---------|------|------|
| `zust /usr`             | 248 000 | 97   | 28   |
| `zust ~/.cache`         | 394 000 | 222  | 37   |
| `zust -t /usr`          | 248 000 | 466  | 31   |
| `zust -j /usr`          | 248 000 | 843  | 169  |
| `zust -L /usr`          | 248 000 | 212  | 87   |
| `zust -e '\.py$' /usr`  | 248 000 | 50   | 32   |

A regex with long bounded repetitions, like `[^/]{0,40}[aeiou].{20}`, is still slower than in
dust: 220 against 137 on `/opt/homebrew`.

## How it works

Every core runs the same loop: take a directory, list it, keep its subdirectories for later.
A core with nothing left takes half of another core's directories.

On macOS, `getattrlistbulk` returns the names and sizes of a whole directory in a few calls.
On Linux, names come from `getdents64` and sizes from `statx`, and a very large directory is
split between idle cores.

Only the entries that can appear in the output are kept in memory, plus the directories and
the files with several hard links.

## Differences from dust

- One thread per core by default.
- Warnings and errors are worded differently.
- Regexes do not support `\p{..}`, `&&`, `--` or `~~`, and `\d` only matches 0 to 9.
- With `-L -s`, a directory reached through several links is counted once.
- With `-f -m`, a directory shows the sum of its files, where dust shows the maximum.
- When dust picks a random order, for example for the same file given in two paths, zust
  always picks the same one.

## License

MIT
