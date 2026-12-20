# claude-review (deprecated path)

This action moved to [`actions/agent-review`](../agent-review/README.md). `actions/claude-review`
is a copy of it with a deprecation warning, kept so workflows that name this path keep working
during the rename; it will be removed in a later major release. Change
`uses: …/actions/claude-review@<tag>` to `uses: …/actions/agent-review@<tag>`; the inputs are the
same (`claude-oauth-token` is still accepted as the old name of `backend-token`).
