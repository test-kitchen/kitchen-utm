require "fiddle"

module Kitchen
  module Driver
    module UtmBridgeInterfaces
      def self.list
        vmnet = Fiddle.dlopen("/System/Library/Frameworks/vmnet.framework/vmnet")
        system = Fiddle.dlopen("/usr/lib/libSystem.B.dylib")
        pointer = Fiddle::TYPE_VOIDP
        size = Fiddle::TYPE_SIZE_T
        copy = Fiddle::Function.new(vmnet["vmnet_copy_shared_interface_list"], [], pointer)
        count = Fiddle::Function.new(system["xpc_array_get_count"], [pointer], size)
        string = Fiddle::Function.new(system["xpc_array_get_string"], [pointer, size], pointer)
        release = Fiddle::Function.new(system["xpc_release"], [pointer], Fiddle::TYPE_VOID)
        interfaces = copy.call
        return [] if interfaces.null?

        begin
          Array.new(count.call(interfaces)) do |index|
            name = string.call(interfaces, index)
            name.to_s unless name.null?
          end.compact
        ensure
          release.call(interfaces)
        end
      rescue Fiddle::DLError => e
        raise ActionFailed, "Cannot list macOS vmnet bridge interfaces: #{e.message}"
      end
    end
  end
end
