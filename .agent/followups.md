## Satellites: replicas simulate independently, so polls can jump between sim times
Goal: visual fidelity.

Each server replica advances its own time index over a time grid anchored at its own last TLE load, and `running`/`steps_per_tick` are per-process too. While `/api/satellites` was cached for a day this was hidden; now that `/api/satellites/v2` is `no-store` (#41), consecutive polls routed to different replicas could show different sim times and satellites jumping.

Found by reading `foster-server/src/satellites.rs`, not reproduced: first check how many replicas run and whether polls are spread across them. A fix could derive the sim time from the wall clock so replicas agree.
