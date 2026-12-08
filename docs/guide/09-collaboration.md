# Working together: Share and Join

[← Guide](README.md)

Two or more people can edit the same song at the same time, like a shared document. Everyone
sees the others' pointers and selections, and audio files copy across in the background.
Desktop app only.

## Share (the host)

1. Click **Share** at the top right of the control bar. The *Share this session* window opens.
2. Click **Start sharing**. A link (a long `3daw1.…` ticket) appears.
3. Click **Copy link** and send it to the other person **privately**: the link is the key to your
   session.

![The Share window](shots/09-share.png)

While you share, the button reads **Sharing**, the window shows how many people are connected,
and the status line reads *Shared (host) · 2 connected · direct · RTT … ms*. "relay" instead of
"direct" means the connection goes through a relay server, which is fine but slower.

**Stop sharing** ends it for everyone. You keep working on your copy.

## Join (a guest)

1. Copy the link you were sent.
2. Click **Join**, paste the link (⌘V) in *Join a session*, press **Return** (or click **Join**).
3. The song opens as a new `Shared….3daw` project next to your current one. Its audio arrives over
   the next moments; the status line counts it (`media a/b`).

![The Join window](shots/09-join.png)

## While you work together

- Each person has a colour: their pointer with a name tag, and outlines on what they selected.
  Someone idle is drawn faded.
- Their initials sit in the control bar. Click one to jump to where that person is.
- **Undo is your own:** ⌘Z undoes your changes, not theirs. Sharing starts a fresh undo history.
- If you run different 3DAW builds, the status line warns you. Update both if something looks off.

## Limits today

- The host is the hub: when the host stops sharing, the session ends.
- A guest cannot share the session onward.
- There is no listen-only mode yet.
- Not in the web version.
- Connections use public relays when a direct connection is not possible.
