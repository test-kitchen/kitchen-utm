# Track managed VMs by UTM UUID

Status: Accepted

Each Kitchen instance imports its own copy of a UTM bundle through UTM's documented automation interface. Kitchen checkpoints the returned UTM UUID before boot and uses it to identify the managed VM during retries and teardown.

UTM display names can change. Using the UUID lets Kitchen recognise a renamed VM and avoids deleting a different VM with the same display name. The driver must preserve sufficient state to recover safely if import succeeds before the UUID is saved.
