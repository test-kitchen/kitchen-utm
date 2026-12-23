require "digest"
require "minitest/autorun"
require "socket"
require "tmpdir"
require "kitchen/driver/utm"

class RemoteBoxSpec < Minitest::Test
  module FakeHypervisor
    attr_reader :imported_box

    private

    def import_box(path, name, _folder)
      @imported_box = File.binread(path)
      @vm = ["owned", "stopped", name]
      @vm.first
    end

    def registered_vms
      @vm ? [@vm] : []
    end

    def utmctl(action, *, timeout:)
      @vm = nil if action == "delete"
    end
  end

  def test_imports_a_remote_box_using_shared_core_config
    archive = "fixture UTM archive"
    digest = Digest::SHA256.hexdigest(archive)
    Dir.mktmpdir do |directory|
      TCPServer.open("127.0.0.1", 0) do |listener|
        worker = Thread.new { serve_archive(listener, archive) }
        begin
          driver = configured_driver(directory, listener.addr[1])
          state = {}
          driver.create(state)

          architecture = Kitchen::Box::Catalog.host_architecture
          assert_equal "GET /bento/boxes/ubuntu-24.04/versions/1.0/providers/utm/#{architecture}/vagrant.box HTTP/1.1", worker.value
          assert_equal archive, driver.imported_box
          lease = state.fetch(:box_cache_lease)
          assert_equal digest, lease.fetch(:digest)
          lease_file = File.join(directory, "cache", digest, "leases", lease.fetch(:token))
          assert File.file?(lease_file)

          driver.destroy(state)
          refute File.exist?(lease_file)
          assert_empty state
        ensure
          worker.kill
          worker.join
        end
      end
    end
  end

  def test_operator_can_retry_a_missing_box_with_a_verified_mirror
    archive = "mirror UTM archive"
    digest = Digest::SHA256.hexdigest(archive)
    architecture = Kitchen::Box::Catalog.host_architecture
    path = "/bento/boxes/ubuntu-24.04/versions/1.0/providers/utm/#{architecture}/vagrant.box"
    Dir.mktmpdir do |directory|
      TCPServer.open("127.0.0.1", 0) do |listener|
        port = listener.addr[1]
        state = {}
        primary = configured_driver(directory, port)
        worker = Thread.new { serve_archive(listener, "", "404 Not Found") }
        assert_raises(Kitchen::ActionFailed) { primary.create(state) }
        assert worker.join(5), "Expected a request to the primary archive"
        assert_equal "GET #{path} HTTP/1.1", worker.value
        assert_nil primary.imported_box
        primary.destroy(state)
        assert_empty state

        mirror = configured_driver(directory, port, url: "http://127.0.0.1:#{port}/mirror#{path}", digest: digest)
        worker = Thread.new { serve_archive(listener, archive) }
        mirror.create(state)
        assert_equal "GET /mirror#{path} HTTP/1.1", worker.value
        assert_equal archive, mirror.imported_box
        assert_equal digest, state.dig(:box_cache_lease, :digest)
        mirror.destroy(state)
        assert_empty state
      ensure
        worker&.kill
        worker&.join
      end
    end
  end

  private

  def configured_driver(directory, port, url: nil, digest: nil)
    path = File.join(directory, "kitchen.yml")
    File.write(path, <<~YAML)
      driver:
        name: utm
        ssh_host: 127.0.0.1
        box_cache: #{File.join(directory, "cache")}
        box_server: http://127.0.0.1:#{port}
        box_namespace: bento
        box_url_template: "%{server}/%{namespace}/boxes/%{platform}/versions/%{version}/providers/%{provider}/%{arch}/vagrant.box"
      platforms:
        - name: ubuntu-24.04
          driver:
            box_version: "1.0"
            #{%Q(box_url: "#{url}") if url}
            #{%Q(box_sha256: "#{digest}") if digest}
      suites:
        - name: default
    YAML
    loader = Kitchen::Loader::YAML.new(project_config: path, process_local: false, process_global: false)
    driver = Kitchen::Config.new(kitchen_root: directory, loader: loader).instances.first.driver
    driver.extend(FakeHypervisor)
  end

  def serve_archive(listener, archive, status = "200 OK")
    socket = listener.accept
    request = socket.gets.strip
    socket.each_line { |line| break if line == "\r\n" }
    socket.write("HTTP/1.1 #{status}\r\nContent-Length: #{archive.bytesize}\r\nConnection: close\r\n\r\n#{archive}")
    request
  ensure
    socket&.close
  end
end
