import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_hbb/solunar/services/solunar_ssh_service.dart';

void main() {
  group('parseSshProxyCommand', () {
    test('parses OpenBSD/macOS nc SOCKS5 command', () {
      final p = parseSshProxyCommand('nc -X 5 -x 127.0.0.1:7890 %h %p');
      expect(p, isNotNull);
      expect(p!.type, SshProxyType.socks5);
      expect(p.host, '127.0.0.1');
      expect(p.port, 7890);
    });

    test('parses nc HTTP CONNECT command', () {
      final p = parseSshProxyCommand('nc -X connect -x 127.0.0.1:8080 %h %p');
      expect(p, isNotNull);
      expect(p!.type, SshProxyType.http);
      expect(p.host, '127.0.0.1');
      expect(p.port, 8080);
    });

    test('parses ncat IPv6 proxy command', () {
      final p = parseSshProxyCommand(
        'ncat --proxy-type socks5 --proxy [::1]:7890 %h %p',
      );
      expect(p, isNotNull);
      expect(p!.type, SshProxyType.socks5);
      expect(p.host, '::1');
      expect(p.port, 7890);
    });

    test('parses Git-for-Windows connect -S and -H commands', () {
      final s = parseSshProxyCommand('connect -S 127.0.0.1:1080 %h %p');
      expect(s?.type, SshProxyType.socks5);
      expect(s?.port, 1080);

      final h = parseSshProxyCommand('connect -H 127.0.0.1:8118 %h %p');
      expect(h?.type, SshProxyType.http);
      expect(h?.port, 8118);
    });

    test('parses socat SOCKS5 and PROXY commands', () {
      final s = parseSshProxyCommand(
        'socat - SOCKS5:127.0.0.1:%h:%p,socksport=7890',
      );
      expect(s?.type, SshProxyType.socks5);
      expect(s?.host, '127.0.0.1');
      expect(s?.port, 7890);

      final h = parseSshProxyCommand(
        'socat - PROXY:10.0.0.2:%h:%p,proxyport=3128',
      );
      expect(h?.type, SshProxyType.http);
      expect(h?.host, '10.0.0.2');
      expect(h?.port, 3128);
    });

    test('returns null for unrelated ProxyCommand', () {
      expect(parseSshProxyCommand('ssh -W %h:%p bastion'), isNull);
    });
  });

  group('SshConnectionProfile proxy serialization', () {
    test('round-trips proxy metadata and strips password when opt-out', () {
      const profile = SshConnectionProfile(
        alias: 'Aliyun',
        host: 'example.com',
        port: 22,
        username: 'root',
        proxy: SshProxyConfig(
          type: SshProxyType.socks5,
          host: '127.0.0.1',
          port: 7890,
          username: 'alice',
          password: 'secret',
        ),
      );

      final withoutPw = SshConnectionProfile.fromMetadataJson(
        profile.toMetadataJson(includePassword: false),
      );
      expect(withoutPw.proxy?.type, SshProxyType.socks5);
      expect(withoutPw.proxy?.host, '127.0.0.1');
      expect(withoutPw.proxy?.port, 7890);
      expect(withoutPw.proxy?.username, 'alice');
      expect(withoutPw.proxy?.password, isEmpty);

      final withPw = SshConnectionProfile.fromMetadataJson(
        profile.toMetadataJson(includePassword: true),
      );
      expect(withPw.proxy?.password, 'secret');
    });
  });

  group('connectViaSshProxy loopback handshake', () {
    test('SOCKS5 no-auth preserves trailing SSH banner bytes', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);

      final serverFuture = server.first.then((client) async {
        final it = StreamIterator<Uint8List>(client);
        expect(await it.moveNext(), isTrue);
        expect(it.current, [0x05, 0x01, 0x00]);
        client.add(const [0x05, 0x00]);
        await client.flush();

        expect(await it.moveNext(), isTrue);
        final req = it.current;
        expect(req[0], 0x05);
        expect(req[1], 0x01); // CONNECT
        expect(req[3], 0x03); // DOMAINNAME
        final domainLen = req[4];
        final domain = utf8.decode(req.sublist(5, 5 + domainLen));
        expect(domain, 'ssh.example.internal');
        final port = (req[5 + domainLen] << 8) | req[6 + domainLen];
        expect(port, 2222);

        // Send SOCKS5 OK reply + immediate SSH banner in the SAME TCP write
        // to verify zero trailing bytes are lost during reader handoff.
        client.add([
          0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0x08, 0xAE,
          ...utf8.encode('SSH-2.0-MockServer\r\n'),
        ]);
        await client.flush();

        expect(await it.moveNext(), isTrue);
        expect(utf8.decode(it.current), 'SSH-2.0-Client\r\n');
        await it.cancel();
        await client.close();
      });

      final sshSocket = await connectViaSshProxy(
        SshProxyConfig(
          type: SshProxyType.socks5,
          host: '127.0.0.1',
          port: server.port,
        ),
        'ssh.example.internal',
        2222,
      );

      final banner = await sshSocket.stream.first;
      expect(utf8.decode(banner), 'SSH-2.0-MockServer\r\n');
      sshSocket.sink.add(utf8.encode('SSH-2.0-Client\r\n'));
      await sshSocket.flush();
      await sshSocket.close();
      await serverFuture;
    });

    test('HTTP CONNECT with Basic auth establishes tunnel', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);

      final serverFuture = server.first.then((client) async {
        final it = StreamIterator<Uint8List>(client);
        expect(await it.moveNext(), isTrue);
        final reqText = utf8.decode(it.current);
        expect(reqText, startsWith('CONNECT 10.20.30.40:22 HTTP/1.1\r\n'));
        expect(
          reqText,
          contains(
            'Proxy-Authorization: Basic ${base64Encode(utf8.encode('u:p'))}\r\n',
          ),
        );
        client.add(
          utf8.encode(
            'HTTP/1.1 200 Connection Established\r\n\r\nSSH-2.0-HttpProxy\r\n',
          ),
        );
        await client.flush();
        await it.cancel();
        await client.close();
      });

      final sshSocket = await connectViaSshProxy(
        SshProxyConfig(
          type: SshProxyType.http,
          host: '127.0.0.1',
          port: server.port,
          username: 'u',
          password: 'p',
        ),
        '10.20.30.40',
        22,
      );

      final banner = await sshSocket.stream.first;
      expect(utf8.decode(banner), 'SSH-2.0-HttpProxy\r\n');
      await sshSocket.close();
      await serverFuture;
    });
  });
}
