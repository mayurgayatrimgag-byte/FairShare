# Togo: together, let's go

A phone app for friends planning a trip together. Everyone enters what they can spend privately, and the app says whether the plan fits everyone without revealing anyone's number. It also handles dates, polls, group chat, pooling budgets and Splitwise-style expense splitting.

- Web app: https://mayurgayatrimgag-byte.github.io/FairShare/ (on iPhone: open in Safari, Share → Add to Home Screen)
- Backend: Supabase. Database setup is in `supabase/schema.sql`.
- Reminders and notifications: run `supabase/reminders.sql` once in the Supabase SQL Editor (after devices.sql). The Android app checks for new reminders about every 30 minutes in the background; the web app shows them on the bell when it is open.
