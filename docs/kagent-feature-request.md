# Feature request (draft): host long-lived external sandboxes such as Amp self-hosted orbs on kagent Sandboxes

## Summary

[Amp self-hosted orbs](https://ampcode.com/news/self-hosted-orbs) let a
workspace run Amp's coding sandboxes on its own compute. Amp sends
`spawn`/`pause`/`delete` jobs to a dispatch program; each orb is a Linux
container whose long-lived `amp orb bootstrap` process holds outbound WSS
connections to `ampcode.com` and `tunnel.ampcode.com`, and gets a
short-lived token on every spawn.

This runs today on Agent Substrate directly (one actor per orb, FULL
snapshot on pause, TLS-passthrough egress, token POSTed through
atenet-router) in the amporbs prototype (github.com/paurosello/amporbs). kagent Sandboxes are the natural
home (API, ownership, UI, auth) but cannot host it in OSS v1.0.0-alpha14,
OSS main (2026-10-21) or Enterprise v1.0.0-alpha11.

## Mapping

| Amp job | kagent Sandbox API |
|---|---|
| spawn | `CreateSandbox` (or `ResumeSandbox`) + start `amp orb bootstrap` with `ORB_TOKEN` |
| pause | `SuspendSandbox` (disk kept), optionally checkpoint under Amp's snapshot id |
| delete | `DeleteSandbox` |

## Gaps, smallest first

1. **TLS-passthrough egress destinations.** Substrate refuses WebSocket on
   intercepted HTTPS (`substrate docs/egress-traffic.md`), so orbs need
   `tls_passthrough` rules, which Substrate supports
   (`ateapi.proto` `TlsPassthroughRule`). kagent main's `EgressPolicy`
   excludes passthrough by design (`docs/architecture/egress-policies.md:275`);
   `app.Options.EgressPolicyCompilers` could emit them but its `Input` has
   no sandbox/template identity, so it can only scope per namespace.
   Ask: a passthrough destination type (hostname list + ports) on
   `EgressPolicy`, or template identity in the compiler `Input`.
2. **Lifetime.** `MaxTTL` is capped at 24h (`service/sandbox/service.go:41`),
   activity does not extend it, and expiry deletes. Ask: no-expiry (or
   caller-renewed) sandboxes whose suspend/resume the caller drives.
3. **Long-lived process.** The guest replaces the image entrypoint
   (`substrate/sandbox.go:79`); processes are in memory, time out (1h
   default) and die on suspend. Ask: run the image's own entrypoint next to
   the guest, or a supervised "service" process restarted on resume, with
   no timeout.
4. **Per-template resources and capabilities.** CPU/memory are
   operator-wide; `security_context.capabilities` is never set. Substrate
   runs every actor as uid 0 (`internal/ocispec/ocispec.go:94`) with only
   KILL, NET_BIND_SERVICE and AUDIT_WRITE, so `sudo`/`apt` need
   SETUID, SETGID, CHOWN, DAC_OVERRIDE, FOWNER… Ask: `resources` and
   `capabilities.add` on `SandboxTemplate`.
5. **Named snapshots for sandboxes.** Checkpoints exist only for Sessions.
   Ask: checkpoint a suspended sandbox under a caller-chosen name and
   create sandboxes from it.
6. **Enterprise authorization.** `Sandbox` and `SandboxTemplate` are
   uncataloged in management RBAC
   (`managementrbac/authorizer.go:36-38`), so any authenticated user may
   use them. Ask: catalog them so a dispatcher identity can be scoped.

## Substrate (upstream) items found on the way

- Honor the image `USER` (uid is hard-coded to 0, `ocispec.go:94`).
- Preserve ownership and setuid bits on unpack
  (`internal/imagecache/unpack.go`), and an opt-in `--allow-suid` per
  SandboxConfig; non-root users cannot exec anything today (verified).
