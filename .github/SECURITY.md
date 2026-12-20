# Security policy

Please report vulnerabilities privately through
[GitHub security advisories][report]. If private reporting is unavailable,
contact [the maintainer](https://github.com/beardedeagle) privately.
Keep sensitive details out of issues, pull requests and benchmark output.

Include the commit or release, Elixir and OTP versions, expected behavior
and a minimal reproduction using synthetic data. For a decoding issue,
give the packet size and format. For an ownership or recovery issue,
describe the consumed revisions and what evidence survived the failure.

The library is experimental. Reports against the current development
branch are welcome. Review the [wire format](../guides/wire_formats.md)
and [ownership requirements](../guides/ownership.md) when integrating it.
Callers supply authentication, fencing and durable storage.

[report]: https://github.com/beardedeagle/ditcs_ex/security/advisories/new
