# Review: an HTTP API for Sylvr, after the CLI (#52)

Status: review only, no decision for v1. Context: [agent-control.md](../spec/agent-control.md) (the channel that is
built), [D17](../spec/v1-decisions.md), and the intent's out-of-scope item "web dashboard on localhost"
([intent](../intent/agent-monitor-whip.md)).

## What an HTTP API would add

- A browser dashboard, which the intent lists for later.
- Clients in any language, without the `Sylvr ctl` binary.
- Streaming updates, which the one-shot socket does not offer.

## Risks that the socket does not have

- **No peer identity on TCP.** A loopback port accepts connections from every local account, and `getpeereid` does not
  exist for TCP. The socket's uid check (R9) cannot be reproduced without a token.
- **Browser attacks on localhost.** A web page the user visits can send requests to `127.0.0.1` (CSRF). A `POST` with a
  `text/plain` or form body needs no preflight, so the request is sent even though the page cannot read the answer. A
  `POST` with `application/json` needs a preflight, which an API that never answers `OPTIONS` refuses, but that is a
  property of one implementation, not a protection.
- **DNS rebinding.** A hostile name can resolve to `127.0.0.1` after a check, so the browser treats it as same-origin.
  Only a `Host` header check defends against that.
- **Port squatting.** Another process can bind the port first. The client would then talk to the wrong server, and a
  fixed port can be taken by a different app that is not Sylvr.
- **Token handling.** A token file must be created 0600 in the 0700 root, rotated, and never shown in a log or a URL. A
  leaked token gives full control, with no peer check behind it.
- **Attack surface.** An HTTP parser, header handling and keep-alive all become code that runs in the app. The socket
  has one framing rule and no parser beyond one JSON line.

## Recommendation

- **v1: no HTTP API.** The socket covers the agent use case. Nothing in the intent needs HTTP before the dashboard.
- **Later, if the dashboard comes:** a separate read-only bridge over the existing `ControlHandler`. It binds
  `127.0.0.1` only, requires a 0600 token file in the data root, checks `Host` and `Origin` on every request, and sends
  `Cache-Control: no-store`. It gets no write commands in its first version (no `send`, no `start`).
- **Decision before building it:** the bridge's capabilities, the token rotation rule, and whether it may be used from
  a hosted agent at all. A hosted agent could read the token file, which is a rights question for D17, not an
  implementation detail.
