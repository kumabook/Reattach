# Reattach Anywhere relay

A Cloudflare Worker that forwards end-to-end encrypted Noise frames between reattachd and the Reattach apps, so a phone can reach a machine with no VPN, domain or open port. One Durable Object per machine holds the sockets and hibernates while they are idle.

The relay never sees plaintext. It knows a random machine ID, when devices connect, and how many bytes pass. It stores the machine ID, a hash of the machine's token and, on the hosted relay, the subscription's transaction ID. It keeps no traffic logs.

The hosted relay at `anywhere.tmux.kumabook.tokyo` asks for the Reattach Anywhere subscription. A relay you run yourself needs no subscription: the App Store app connects to it with Reattach Pro (a one-time purchase), and a Debug build you run from Xcode connects for free.

## Run your own relay

You need a Cloudflare account (the free plan is enough) and Node.js. No domain is needed.

1. Remove the `routes` line from `wrangler.jsonc`. It binds the hosted relay's domain.
2. Deploy:

   ```bash
   cd relay
   npm install
   npx wrangler deploy
   ```

   Wrangler asks you to log in to Cloudflare the first time, then prints the relay's address, such as `https://reattach-relay.<your-subdomain>.workers.dev`.
3. On the machine running tmux:

   ```bash
   reattachd init --relay wss://reattach-relay.<your-subdomain>.workers.dev
   ```

   Scan the QR code in the Reattach app. The App Store app asks for Reattach Pro the first time it pairs with your own relay; a Debug build of `ios/` that you run from Xcode doesn't.

A relay without the App Store Server API key (`APPSTORE_ISSUER_ID`, `APPSTORE_KEY_ID`, `APPSTORE_PRIVATE_KEY`) serves every device without asking for the subscription.

Devices still have to complete the Noise handshake against the machine key pinned from the QR code and be registered with reattachd, so knowing your relay's address is not enough to reach the machine.

## Development

```bash
npm run dev     # local relay on http://localhost:8787
npm run check   # type-check
```

Set `STOREKIT_TESTING=1` (for example in `.dev.vars`) to require the subscription locally and trust transactions signed by Xcode's StoreKit testing.
