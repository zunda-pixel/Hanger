# Hanger

Run Claude Code and Codex across several Macs, and let them share the iOS simulators you already have.

> [!NOTE]
> Hanger is at an early stage. It can run agent sessions on paired Macs, with a copy of your code, and share
> simulators within each Mac. The app shows how busy your Macs are and opens their sessions. Progress is tracked in the [milestone issues](https://github.com/zunda-pixel/Hanger/issues).

## Why

- Several agents working at once exhaust one Mac's CPU, memory and storage.
- Claude Code, Codex and other agents each keep their own list of sessions.
- Agents compete for the same simulator, or create new ones that fill the disk.

## What it will do

- **Sessions on any Mac.** Start an agent on the Mac with room to spare, and attach to it from another one.
- **One simulator per session.** Existing simulators are lent out in turn. Hanger never creates new ones.
- **Remote builds.** Keep the agent local and send only the build and the simulator to another Mac.

## Design

Each Mac runs a daemon, `hangerd`, which owns that Mac's sessions, simulators and build slots. There is no
central server. The CLI and the app talk to the local daemon, which relays to paired Macs over the local
network or Tailscale.

| Target | Role |
|---|---|
| `HangerCore` | Shared models and paths |
| `HangerDaemon`, `hangerd` | The daemon |
| `HangerGit` | Packs up a repository to send to another Mac |
| `HangerLauncher` | Starts sessions in a copy of a repository, for the CLI and the app |
| `HangerClient` | Client library for the CLI, the MCP server and the app |
| `hanger` | Command-line tool |
| `HangerMCP` | MCP server for agents |
| `HangerUI`, `App/` | The Mac app |
| `hanger-shim` | Stands in for `xcrun` and `xcodebuild` inside a session |

## Using sessions

```sh
swift build -c release
.build/release/hanger daemon install        # start hangerd now and at every login
.build/release/hanger session new --agent claude --repo ~/src/my-app
```

Press Control-] to detach. The agent keeps running, and any terminal on this Mac or a paired one can pick it
up again.

```sh
hanger session list
hanger session attach 1a2b                  # the start of an ID is enough
hanger session stop 1a2b
hanger session new --agent codex --continue # resume the latest conversation
```

- Agents start through your login shell (zsh or bash), so they are found on your usual `PATH`. For one that is
  not, pass `--executable`.
- `session list` shows `waiting` when the agent has finished, or needs an answer or an approval. After you
  approve a tool, it shows `running` once that tool is done.
- Codex asks you to review Hanger's hooks the first time, and reports nothing until you trust them.
- If you pass your own `--settings` to Claude Code, the state stays `running`.
- Sessions end when `hangerd` stops. Use `--continue` or `--resume` to pick the conversation up again.
- Keep `hangerd` and `hanger-shim` next to `hanger`, and run `hanger daemon install` again after moving them.

## Pairing Macs

Run this on one Mac. It prints a code that works once, for ten minutes.

```sh
hanger host invite
```

Then run this on the other one, with the first Mac's ID or name:

```sh
hanger host nearby                          # Macs on this network that can be paired
hanger host pair "Mac Studio" XXXX-XXXX-XXXX-XXXX
hanger host list
hanger host remove "Mac Studio"             # run it on both Macs
```

- **A paired Mac can run any command on the other one, as you.** Only pair Macs you own.
- Macs talk over TLS, and each accepts only the certificates it saw while pairing. Their keys are in
  `hangerd`'s own directory, which only you can read.
- `hangerd` listens only while an invitation is open or a Mac is paired. It uses port 7423, or the
  `HANGER_PORT` set when you ran `hanger daemon install`, and turns away addresses outside the local network
  and Tailscale.
- Macs on the same network find each other with Bonjour, even after an address changes. While `hangerd`
  listens, anyone on the network can see the Mac's name and that it runs Hanger.
- For Macs on different networks, install [Tailscale](https://tailscale.com) on both, and use the name or
  the 100.x address it gives them: `hanger host pair mac-studio.tail1234.ts.net XXXX-…`.

Once Macs are paired, start sessions on either of them and use them from both:

```sh
hanger session new --on "Mac Studio" --agent claude --repo ~/src/my-app
hanger session new --on auto --agent claude   # the Mac with the most room
hanger session list                         # sessions on every paired Mac
hanger session attach 1a2b                  # wherever it runs
hanger host status                          # how busy each Mac and session is
```

- A session keeps running on its Mac when the connection drops. Attach again to continue.
- `--on auto` compares idle cores, free memory and running sessions, and avoids Macs that are hot, short of
  memory or low on disk. This Mac wins when the others are hardly better. Every Mac needs the agent installed
  and signed in, as Hanger does not check that.

### Your code on the other Mac

`--on` gives the session its own copy of the repository, on a new branch, with your uncommitted changes.
Your own files, index and branches do not change. The first copy sends the whole history, and later ones only what is
new.

```sh
hanger workspace list --on "Mac Studio"
hanger workspace remove 5f6e --on "Mac Studio"
```

- The agent's work stays on the other Mac until it is pushed. `origin` is the same as in your repository, and
  pushing needs that Mac's own access to it.
- Files that Git ignores, such as `.env`, are not sent, nor are changes you hid with `skip-worktree`. Git LFS
  files arrive as pointers. Submodules and other repositories inside yours arrive empty.
- Copies are in `~/Hanger/workspaces` and stay until you remove them. `remove` refuses while a session runs
  there, or when there are changes, commits or stashes that are on no remote branch. After a squash merge, use
  `--force`. Ignored files are deleted.
- The history the copies share stays in `hangerd`'s `repositories` directory, so that the next copy is quick to
  send.
- Pass `--workspace 5f6e` to work in a copy again, for example with `--continue`. Pass `--no-copy` to use a
  directory that already exists there at the same path.

## The app

Open `App/Hanger.xcodeproj` in Xcode and run it. The first time, Xcode asks whether to trust SwiftTerm's build
plug-in, which generates its version information. `hangerd` has to be running already.

- The sidebar lists this Mac and the paired ones with their load, and the sessions on each.
- Select a Mac to see which session uses each of its simulators, and who is waiting for one.
- Select a session to use its terminal. Choosing something else detaches, and the session keeps running.
- Session > New Session… starts Claude Code or Codex in a folder, on the Mac you choose or on the one with the
  most room. Other Macs work in a copy of the repository unless you turn that off.
- A notification tells you when a session waits for you or ends, even while the window is closed. Click it to open
  the session. The app has to be running.
- Session > Stop Session… ends the agent.

## Sharing simulators

```sh
hanger sim take --device "iPhone 18 Pro"  # waits for a free one, boots it and prints its UDID
hanger sim list
hanger sim release
hanger sim list --on "Mac Studio"
hanger sim screenshot screen.png --on "Mac Studio"
hanger sim log --on "Mac Studio" --predicate 'subsystem == "com.example.App"'
```

- `--device` takes a device type, a simulator's name or a UDID. Leave it out to accept any iPhone or iPad.
- Inside a session the simulator belongs to that session. Elsewhere, say which process it belongs to with
  `--owner-pid $$`. Either way, it is returned when its holder ends.
- Inside a session, `xcrun simctl` and `xcodebuild test` only work on the simulator the session holds, and
  creating or deleting simulators is refused. `booted` means the one it holds.
- In a session's zsh, `ZDOTDIR` points at a read-only directory that loads your own files. Edit those by
  their real path.
- Claude Code and Codex sessions are connected to `hanger mcp`, so agents can borrow and return simulators
  themselves. That also covers work they do through Xcode, as long as they follow it.
- This is a guard rail, not a sandbox. Xcode itself, `/usr/bin/xcrun` by its full path, and login shells other
  than zsh that an agent starts are not covered.
- `hanger sim screenshot` and `hanger sim log` look at any running simulator, whoever holds it. They change nothing.
- Simulators that something else booted are never lent out or shut down.
- Simulators that Hanger booted shut down after five minutes without a holder, and when `hangerd` stops.

## Sharing the processor

Inside a session, `xcodebuild` waits until this Mac has room for another build. Elsewhere, and for other tools, ask
for that yourself:

```sh
hanger run -- swift build
hanger job list                           # builds that run or wait
```

- One build always runs. More run side by side when there are four cores and 8 GB of memory for each, and the Mac is
  not busy, hot or short of memory.
- Builds that use the same derived data run one after another, so they do not fail on a locked build database.
  That is known for `xcodebuild` itself, not for scripts that call it.
- What a build starts counts as part of it, so it does not wait again.
- `hanger run` becomes the command: output, signals and the exit code are its own.
- This is a guard rail too. Xcode, and commands started without Hanger, are not counted.

With `--on`, only the build runs on another Mac, while you and your agent stay here:

```sh
hanger run --on "Mac Studio" -- xcodebuild -scheme App -resultBundlePath App.xcresult test
hanger run --on auto -- swift test         # the Mac with the most room
```

- The repository is sent as for a session, uncommitted changes included and ignored files left out. An argument that is a
  path into the repository is translated, but not one inside another argument, as in `SYMROOT=/path`. Nothing the command writes comes back, except its output and the bundle you name with
  `-resultBundlePath`.
- The other Mac keeps the copy for the next build of the same repository, so that one only builds what changed.
  `hanger workspace list` shows these copies, and `hanger workspace remove` frees the space.
- The command waits for its turn there. It is stopped when you press Ctrl-C or the connection is lost.
- It gets a login shell's environment there, not yours, and no terminal or input. Simulators that `xcodebuild`
  picks there by itself are not reserved.

## Development

Requires macOS 27 or later and Xcode 27 or later.

```sh
swift build
swift test
```

Set `HANGER_HOME` to keep a development daemon's files apart from the default
`~/Library/Application Support/Hanger`.

## License

[Apache License 2.0](LICENSE)
