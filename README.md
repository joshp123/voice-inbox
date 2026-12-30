# Voice Inbox

Press the Action button on Apple Watch Ultra, speak, then press again to send a note to one dedicated T3 Code thread. The on-screen mic works too. The Watch keeps interrupted recordings as drafts. History distinguishes a phone receipt from a relay receipt.

<a href="https://cdn.jsdelivr.net/gh/joshp123/voice-inbox@main/media/routing.mp4">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="media/routing.jpg">
    <img src="media/routing.webp" alt="One Watch note becomes a Bloodshot idea, Saturday dinner plans and an unresolved booking check in T3 Code.">
  </picture>
</a>

[Watch with sound · 30s](https://cdn.jsdelivr.net/gh/joshp123/voice-inbox@main/media/routing.mp4)

The [Watch recording](media/lighting.jpg) goes [via iPhone to the Mac](media/relay.jpg). T3 transcribes it locally. The relay sends the transcript and matching project and thread titles to [one inbox](media/routing.jpg).

In this example, the inbox links the lighting idea to **Resolve lighting** and the fish tacos to **Dinner plans**. The possible booking keeps the whole note open for review. The inbox doesn't read email or start work in linked threads.

**More examples**

1. [Dictate an idea · 11s](https://raw.githubusercontent.com/joshp123/voice-inbox/main/media/voice-inbox.mp4) “Add an idea for the weather app. Show the next dry hour on the watch face.”
2. [Correct it in the same thread · 8s](https://raw.githubusercontent.com/joshp123/voice-inbox/main/media/correction.mp4) “Actually, make that the next dry half hour.”

The [Bloodshot](https://github.com/anomalyco/bloodshot) animations use [Watch simulator captures](media/recording.jpg), synthetic speech and [recreated T3 conversations](media/thread.jpg). Timing is condensed.

## Setup

Use an Apple silicon Mac with Xcode 27, XcodeGen, Tailscale and T3 Code. The Mac and iPhone need iCloud Keychain on the same Apple Account. Sign both targets with the same development team and bundle prefix. The phone needs Tailscale and a paired Watch. Deployment targets are iOS 26 and watchOS 26.

1. On the Mac, run T3 locally on port 3773 with local English transcription enabled. Start a dedicated Codex thread in Auto or Supervised mode, send a first message and wait for it to finish. Use the thread ID and your Apple team ID below.
2. Run these commands on the Mac. Use a free Tailscale Serve port 8797. Keep this endpoint private to the tailnet.

```sh
make relay THREAD="$THREAD"
tailscale serve --bg --https=8797 http://127.0.0.1:8797
make pair TEAM="$TEAM"
```

If T3 runs on a separate Mac, run the first two commands there and use `make pair TEAM="$TEAM" PAIR_HOST="$SSH_HOST"` on the Mac that syncs Keychain with the iPhone. The invitation travels over SSH directly into the signed helper.

3. Open VoiceInbox.xcodeproj and run VoiceInbox on the iPhone. Install the embedded WristInbox on the paired Watch. Open the phone app once. The Mac publishes only the relay address and submission key to iCloud Keychain. Sync may take a moment.
4. On the Watch, choose Settings → Action Button → Action → Control, then Control → Voice Inbox. Allow microphone access on first use.

The generated project reads the team and bundle prefix from the ignored Local.xcconfig. To override the team-based prefix, pass the same ID to each make command. Use make test for local delivery and relay checks. No simulator or live T3 requests are needed for those checks.

## Operation

The Watch passes audio to the phone. The relay accepts it after local storage, then sends the transcript and suggested project and thread titles to T3. Voice is never permission to execute a consequential action. The relay follows the dedicated Codex thread’s mode and pauses on a pending approval or an unsupported mode.

In Auto, the agent can use tools without a prompt. The default Watch.md asks it to investigate clear requests, start research when explicitly requested and leave consequential decisions for confirmation. These instructions guide behaviour. T3 controls actual permissions. Auto receipts stay visible in the thread. In Supervised, the default brief limits the agent to the supplied context and the relay can settle routine receipts again. Updating the relay preserves your existing Watch.md, including any previous tool restrictions.

The Mac keeps its configuration and SQLite inbox in ~/Library/Application Support/VoiceInbox. Edit Watch.md there to customise the brief. Transcripts persist. Held notes and decisions retain audio. Run python3 Relay/read.py to inspect the inbox. T3 retains its own history. Local transcription keeps audio on your devices. The configured T3 provider receives text, project names and matching thread titles.

The relay starts at login. To rotate the submission key, run `make relay THREAD="$THREAD" ROTATE=1` on the host and repeat the pairing command. `make forget TEAM="$TEAM"` removes the Keychain item but cannot revoke a copied key. Use port 8797 for this build. Stop the service and disable its route with the following commands.

```sh
launchctl bootout "gui/$(id -u)/dev.voiceinbox.relay"
mv ~/Library/LaunchAgents/dev.voiceinbox.relay.plist ~/Library/Application\ Support/VoiceInbox/
tailscale serve --https=8797 off
```

iOS schedules retries when the relay is offline. Rejected audio stays on the phone under Library/Application Support/Pending with a .held suffix. For a stalled queue, check service.log on the host and any pending approval in T3.

This uses T3's internal orchestration v2 and voice APIs. Changes to those APIs may require a relay update.
