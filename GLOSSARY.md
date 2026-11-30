# Kitchen UTM

Kitchen UTM uses virtual machines to provide isolated test environments for Test Kitchen.

## Language

**Box**

A reusable virtual machine archive distributed for a specific provider and guest architecture.

**Box registry**

A service that lists available **Box** versions and supplies their download locations.

**UTM bundle**

A `.utm` package containing a virtual machine's configuration and disk images.

**Kitchen instance**

A Test Kitchen suite and platform pairing with its own test environment.

**Managed VM**

The virtual machine created for a **Kitchen instance** and owned by that instance for its lifetime.

**Boot ISO**

A local ISO file that UTM attaches as removable media before a **Managed VM** starts. The caller owns the file.
