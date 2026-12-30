# zust
zust shows what takes up space on a disk, as a tree of the largest files and directories.

It is a faster rewrite of [dust](https://github.com/bootandy/dust) in Zig, with the same options
and the same output. It runs on macOS and Linux.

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

Homebrew 7 needs the `trust` line for any tap outside its own.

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
| `zust -e '\.py$' /usr`  | 248 000 | 54   | 29   |

## How it works

Every core runs the same loop: take a directory, list it, and keep its subdirectories for
later. A core that runs out takes half of the directories another core has left.

On macOS, `getattrlistbulk` returns the names and sizes of a whole directory in a few calls.
On Linux, names come from `getdents64` and sizes from `statx`, and a very large directory is
split between idle cores.

Only the entries that can appear in the output are kept in memory, plus the directories and
the files with several hard links.

## Differences from dust

- One thread per core by default.
- Errors about wrong options or regexes are worded differently.
- With `-L`, dust follows links that lead back to a parent until the system stops it. This can
  take very long, and with `-s` the same files are counted many times. zust skips those links.
- dust reports an error for paths longer than the system allows. zust reads them.
- In a few cases dust's output changes from run to run, for example when two paths lead to the
  same file. zust always prints the same thing.

## License

MIT. The Unicode tables in `src/unicode` have [their own license](src/unicode/LICENSE).
