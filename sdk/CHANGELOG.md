# Changelog

The Python and TypeScript SDKs are released together, with one version. Before 1.0.0, any release may change the API, as [OSMates' own](https://osmates.com/docs/api) may.

## [Unreleased]

### Added

- `run` and `clone` take a container image, such as `python:3.12-slim`, in place of a machine. Needs the OSMates release after 0.11.1.

## [0.1.0]

The first release on PyPI, as `osmates`, and on npm, as `@osmates/sdk`. Built for OSMates 0.11.

### Added

- Create, clone, start, stop, snapshot, revert and delete machines, run programs in them, take screenshots and send input.
- Run one command in a throwaway clone.
- Drivers that give a machine's desktop to the computer-use tools of Anthropic's and OpenAI's SDKs.
- In Python, a provider for OSWorld, an environment for Harbor, and agent trajectories.
