## PR #95 description needs before/after metrics

The reviewer asked that the PR description include dot count and `/state?machine=visitors` size before/after. These require running the server against real visitor data to measure:

- Raw point count (before grouping)
- Grouped dot count after 2° cell aggregation + LIMIT 500
- SSE payload size for `visitors` machine state before and after

Needs someone with access to a running instance to populate these numbers.
