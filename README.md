# snes-forth

A Forth written for the Super Nintendo's 65C816! Created as a part of [SNESDEV
2025](https://itch.io/jam/snesdev-2025).

I've created a couple of games with snes-forth:
 - [Pickle Porter](https://github.com/Acedio/pikuru), for SNESDEV 2026
 - [Super Sokonyan](https://github.com/Acedio/super-sokonyan) for SNESDEV 2025

## Implementation

snes-forth is a subroutine-threaded Forth written in Lua. The host system
executes Forth and compiles to 65C816 assembly for the target. `ca65` can then
be used to assemble binaries for the SNES.

More details later! 🚧
