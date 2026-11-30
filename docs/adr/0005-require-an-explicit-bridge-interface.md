# Require an explicit host interface for bridging

Status: Accepted

Opting into bridged networking replaces the box’s network topology with one QEMU adapter attached to the selected macOS interface. The driver uses vmnet’s list of eligible interfaces because macOS can report interfaces that QEMU cannot bridge. Bridge configuration requires an interface and has no implicit interface selection.

Kitchen records the interface before import and checks the resulting UTM adapter before boot. The bridged network supplies guest addressing. Kitchen uses its ordinary SSH endpoint discovery or an explicit guest address.
