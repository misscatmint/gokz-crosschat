# gokz-crosschat

Shares chat, joins and leaves, admin messages, map changes, finished runs, new
server records, global top times and jumpstats between GOKZ servers that use
the same MariaDB database.

```
SRS | Bill has joined the server.
SRS | Bill : anyone up for a race?
SRS | Bill finished kz_example in PRO 01:23.45 (-00:02.10) [#1/5] [VNL]
SRS | Bill set a new PRO RECORD on kz_example [VNL]
SRS | Bill is now #7 in the GLOBAL PRO TOP [VNL]
SRS | Bill jumped 281.34 units with a Long Jump
SRS | (ALL) ADMIN: restarting in 5 minutes
SRS | ADMIN: Changing map to kz_example...
```

Each line starts with the sending server's own GOKZ prefix, colors included.
Everything except chat is shown in each player's language.

Admin messages are the ones sent with `sm_say` or `@`. Map changes are the
ones SourceMod announces, such as `sm_map`. The admin's name is only shown if
`sm_show_activity` shows it to every player on the sending server.

Leaves show the reason, kicks included. Players who come back within two
minutes of a map change don't show as leaving and joining. For those who
don't, the leave shows after the two minutes.

GOKZ shows runs, records, global top times and jumpstats from other servers
the way it does ones from the same server, with their sounds. Jumpstats follow
each player's "Min Chat Broadcast Tier" and "Min Sound Broadcast Tier"
options.

Messages starting with `!` or `/`, admin-only chat, private messages and
messages from gagged players stay on their own server. Lines from other
servers are only shown and never run as commands.

## Settings

Give each server its own `gokz_chat_prefix` in
`cfg/sourcemod/gokz/gokz-core.cfg`, such as `"{green}SRS {grey}| "`. With
GOKZ's default (`KZ | `) on every server, nothing shows where a line is from.

`cfg/sourcemod/gokz/gokz-crosschat.cfg`:

- `gokz_crosschat_min_jump_tier` (default 5) - lowest jumpstat tier this
  server sends to the others: 0 = none, 1 = Meh, 2 = Impressive, 3 = Perfect,
  4 = Godlike, 5 = Ownage, 6 = Wrecker. Meh covers nearly every normal jump.

## Requirements

- SourceMod 1.12.
- A `gokz` entry in `databases.cfg` that points every server at the same
  MariaDB database. The plugin creates its table, `CrossChat`, there.
- For chat, a gokz-chat with the `GOKZ_CH_OnChatMessage` forward, which isn't
  in a GOKZ release yet.
- For runs and records, a gokz-localranks with the `GOKZ_LR_BroadcastTime` and
  `GOKZ_LR_BroadcastRecord` natives, which aren't in a GOKZ release yet.
- For global top times, gokz-global and gokz-globalbroadcast, which isn't in a
  GOKZ release yet.
- For jumpstats, a gokz-jumpstats with the `GOKZ_JS_GetDistanceTier` and
  `GOKZ_JS_BroadcastJumpstat` natives, which aren't in a GOKZ release yet.
- GOKZ, with gokz-localdb, gokz-localranks and gokz-jumpstats.

## How it works

Each server adds its messages to the `CrossChat` table and checks it for new
ones every second. Chat is stored as the finished line. Everything else is
stored as data, such as the player, map and time, and the server that shows it
writes the line, through GOKZ for runs, records, global top times and
jumpstats. Messages that couldn't be shown within 30 seconds are skipped, and
rows older than a day are deleted when a map starts.

## Building

`make` builds the plugin with `spcomp64` from `PATH` (set `SPCOMP` to use
another compiler). `make dist SMDIR=<SourceMod scripting folder>` builds the
release zip.

The headers in `addons/sourcemod/scripting/include` are copied from GOKZ
3.8.0, except `gokz.inc`, which has a chat color fix, `gokz/chat.inc`, which
has the new forward, `gokz/localranks.inc` and `gokz/jumpstats.inc`, which
have the new natives, and `gokz/globalbroadcast.inc`, which is new.

## License

AGPL-3.0, see `LICENSE.txt`. The GOKZ headers are GPL-3.0, from
[GOKZ](https://github.com/KZGlobalTeam/gokz).
