# frozen_string_literal: true

require "minitest/autorun"
require "openssl"
require "socket"
require "tmpdir"
require "timeout"
require_relative "../lib/spinoff/postgres"

# A connection that requires TLS never carries on without it. The servers here are the test's own,
# so it needs no PostgreSQL.
class PostgresTlsTest < Minitest::Test
  SSL_REQUEST = [8, 80_877_103].pack("NN")

  def test_required_tls_is_not_replaced_by_plaintext
    sent = refused("sslmode=require") do |socket|
      socket.write("N") # this server has no TLS
      socket.read
    end
    assert_empty sent, "nothing may follow the refusal, not even the user's name"
  end

  def test_an_untrusted_certificate_is_refused
    Dir.mktmpdir("spinoff-tls") do |dir|
      trusted = File.join(dir, "root.crt")
      File.write(trusted, certificate(OpenSSL::PKey::RSA.new(2048)).to_pem)
      key = OpenSSL::PKey::RSA.new(2048)
      context = OpenSSL::SSL::SSLContext.new
      context.key = key
      context.cert = certificate(key)

      sent = refused("sslmode=verify-full&sslrootcert=#{trusted}") do |socket|
        socket.write("S")
        begin
          OpenSSL::SSL::SSLSocket.new(socket, context).accept.read
        rescue OpenSSL::SSL::SSLError
          ""
        end
      end
      assert_empty sent
    end
  end

  private

  # Connects to a server that runs the block after the request for TLS, and returns the block's value.
  def refused(options)
    server = TCPServer.new("127.0.0.1", 0)
    answer = Thread.new do
      socket = server.accept
      assert_equal SSL_REQUEST, socket.read(8)
      yield socket
    ensure
      socket&.close
    end
    url = "postgres://ada:secret@localhost:#{server.addr[1]}/app?hostaddr=127.0.0.1&gssencmode=disable&connect_timeout=5&#{options}"
    Timeout.timeout(20) do
      assert_raises(Spinoff::ConnectionLost) { Spinoff::Postgres.new(url) }
      answer.value.to_s
    end
  ensure
    server&.close
  end

  def certificate(key)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = rand(1..1_000_000)
    cert.subject = cert.issuer = OpenSSL::X509::Name.parse("/CN=localhost")
    cert.public_key = key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    cert.sign(key, OpenSSL::Digest.new("SHA256"))
  end
end
