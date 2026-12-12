# LinkDesk Peer-to-Peer Binary Protocol (v1)

LinkDesk is a native, symmetric, low-latency peer-to-peer keyboard & mouse sharing engine (macOS <-> Windows).
No `deskflow-core`, no Qt, no master/slave role swapping.

## Ports
- `24900/UDP`: Encrypted real-time input stream (mouse, keyboard, enter/leave, heartbeat/ping)
- `24901/UDP`: LAN peer discovery (broadcast/unicast announce)
- `24902/TCP`: Independent encrypted clipboard channel (never blocks input)

## Encryption (Hardware-Accelerated AES-256-GCM)
- Shared 256-bit key derived from user pairing secret via `SHA256("LinkDesk/v1/Key:" + secret)` (both macOS CryptoKit and Windows .NET `AesGcm` produce identical 32-byte keys).
- UDP Datagram Layout:
  - Bytes `0..3`: 32-bit random sender session salt (uint32 LE)
  - Bytes `4..11`: 64-bit strictly increasing packet sequence counter (uint64 LE)
  - Bytes `12..N-17`: AES-256-GCM ciphertext (Nonce = bytes `0..11`, AAD = empty)
  - Bytes `N-16..N-1`: 16-byte GCM authentication tag

## Plaintext Payload Types (Little-Endian)
- `0x01 HEARTBEAT` (1 byte)
- `0x02 ENTER` (7 bytes): `[0x02][edge: u8][fraction: f32 LE][senderEdgeToPeer: u8]`
  - `edge`: `0=left, 1=right, 2=top, 3=bottom` (the edge on receiver where cursor enters)
- `0x03 LEAVE` (6 bytes): `[0x03][exitEdge: u8][fraction: f32 LE]`
- `0x04 MOUSE_REL` (5 bytes): `[0x04][dx: i16 LE][dy: i16 LE]`
- `0x05 MOUSE_BTN` (3 bytes): `[0x05][button: u8 (1=L,2=R,3=M,4=X1,5=X2)][down: u8 (0/1)]`
- `0x06 MOUSE_WHEEL` (6 bytes): `[0x06][dx: i16 LE][dy: i16 LE][flags: u8 (bit0=trackpad)]`
- `0x07 KEY_EVENT` (4 bytes): `[0x07][hidUsage: u16 LE][down: u8 (0/1)]`
- `0x08 RELEASE_ALL` (1 byte): Force release all pressed keys & mouse buttons
- `0x09 LAYOUT_SYNC` (2 bytes): `[0x09][peerEdgeFromSender: u8]`
- `0x0A PING` (9 bytes): `[0x0A][timestampUs: i64 LE]`
- `0x0B PONG` (9 bytes): `[0x0B][timestampUs: i64 LE]`

## Loop-Prevention Magic Tag
- `0x464C4E4B` (`"FLNK"`)
- macOS: `CGEventSetIntegerValueField(event, .eventSourceUserData, 0x464C4E4B)`
- Windows: `INPUT.mi.dwExtraInfo = 0x464C4E4B` / `INPUT.ki.dwExtraInfo = 0x464C4E4B`
- Any hook seeing this tag immediately passes it through to the OS without recapturing or forwarding.

## Independent TCP Clipboard Frame (Port 24902)
- `[4B payloadLen: u32 LE][12B Nonce][Ciphertext][16B GCM Tag]`
- Plaintext: `[0x01 (UTF-8 Text)][UTF-8 bytes]`

## Optional v1 motion checkpoints

New senders append 12 bytes inside the encrypted payload of ENTER, MOUSE_REL,
MOUSE_BTN and MOUSE_WHEEL. The original prefix remains readable by v1 peers.
The suffix is [stream: u32 LE][totalX: i32 LE][totalY: i32 LE]. Increment the
stream and zero both totals once per ENTER action, before sealing its repeated
copies. Accumulate transmitted logical deltas with wrapping arithmetic.

After authentication, scope incoming totals to the sender salt and stream.
Ignore duplicate ENTER copies and stale movement. Apply the difference from
the last totals before delivering the corresponding button or wheel event.
Use the authenticated frame sequence for ordering, allowing gaps. A zero-delta
MOUSE_REL after a pause carries the final totals. Legacy messages without
the suffix retain relative movement semantics. These checkpoints recover net
motion, not intermediate paths or missing button/key events.
