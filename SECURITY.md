# Security policy

Report vulnerabilities privately via GitHub Security Advisories on this repository.
Do not open public issues for security reports.

urig is a local-first static analyzer: it parses untrusted source files with
untrusted content. Hardening priorities: parser memory safety (bounds-checked
slices, no unchecked casts), no code execution of analysed files, no network
calls other than the explicitly enabled `serve`/`mcp` surfaces.
