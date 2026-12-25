# Security policy

## Supported versions

| Version | Supported |
| :--- | :--- |
| `main` | Yes |
| `0.2.0` | Yes |
| Older versions and commits | No |

## Reporting a vulnerability

Please do not open a public issue, pull request, or discussion. Use
[GitHub Private Vulnerability Reporting](https://github.com/William-BnCRocks/punch/security/advisories/new)
and include:

1. The module and function, for example `punch.json.parse`.
2. The type and the input that show the problem, if possible as a Zig test.
3. The Zig version, target, and optimize mode.
4. The effect, such as an out-of-bounds access or a crash.

We acknowledge a report within 48 hours and triage it within 7 days. We agree
on the time of publication with the reporter.

## Scope

Punch reads untrusted text into typed values. It does not allocate, open files
or connections, or implement authentication or cryptography. In scope are
memory errors, panics, and wrong results on untrusted input in:

- Command line parsing (`src/cli.zig`).
- JSON parsing and encoding (`src/json.zig`).
- HTTP route matching, and query and form parsing (`src/http.zig`,
  `src/fields.zig`).
- Multipart boundaries, part headers, and bodies (`src/multipart.zig`).
- Percent encoding and decoding (`src/percent.zig`).
- The `MAX_*` limits and the bounds of buffers that the caller supplies
  (`src/storage.zig` and all of the above).
- Schemas and descriptions derived at compile time, when they do not agree with
  what the parser accepts (`src/mcp.zig`, `src/docs.zig`).

Out of scope are the transport, the storage, and the authorization of the
program that uses punch, and types or source text chosen by an attacker at
compile time.
