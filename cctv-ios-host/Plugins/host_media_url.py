"""HTTP transport encoding without changing already escaped/signed URL bytes."""
import urllib.parse


def http_url(value):
    parts = urllib.parse.urlsplit(str(value or ''))
    if parts.scheme.lower() not in ('http', 'https') or not parts.hostname:
        raise ValueError('invalid HTTP media URL')
    if parts.username or parts.password or any(c in str(value) for c in '\r\n\x00'):
        raise ValueError('invalid HTTP media URL')
    host = parts.hostname.encode('idna').decode('ascii')
    if ':' in host:
        host = '[' + host + ']'
    if parts.port:
        host += ':' + str(parts.port)
    # Preserve %, +, query order and separators: re-encoding an existing escape
    # or parsing/rebuilding a signed query changes its signature.
    path = urllib.parse.quote(parts.path, safe="/%:@!$&'()*+,;=-._~")
    query = urllib.parse.quote(parts.query, safe="%/?@!$&'()*+,;=:-._~[]")
    return urllib.parse.urlunsplit((parts.scheme, host, path, query, ''))


import http.client
import ipaddress
import socket
import ssl
import urllib.request

_CGNAT_NET = ipaddress.ip_network('100.64.0.0/10')
_FAKE_IP_NET = ipaddress.ip_network('198.18.0.0/15')
_NAT64_WKP_NET = ipaddress.ip_network('64:ff9b::/96')
_NAT64_LOCAL_NET = ipaddress.ip_network('64:ff9b:1::/48')


def unwrap_embedded_ipv4(ip):
    mapped = getattr(ip, 'ipv4_mapped', None)
    if mapped is not None:
        return mapped
    if getattr(ip, 'version', None) == 6 and (ip in _NAT64_WKP_NET or ip in _NAT64_LOCAL_NET):
        return ipaddress.IPv4Address(int(ip) & 0xffffffff)
    return ip


def is_global_public_ip(ip, allow_fake_ip=False):
    ip = unwrap_embedded_ipv4(ip)
    if getattr(ip, 'version', None) == 4:
        if ip in _FAKE_IP_NET:
            return bool(allow_fake_ip)
        if ip in _CGNAT_NET:
            return False
    return bool(ip.is_global) and not (
        ip.is_private or ip.is_loopback or ip.is_link_local
        or ip.is_multicast or ip.is_reserved or ip.is_unspecified
    )


def classify_non_public_ip(ip):
    ip = unwrap_embedded_ipv4(ip)
    if getattr(ip, 'version', None) == 4:
        if ip in _FAKE_IP_NET:
            return 'fake_ip'
        if ip in _CGNAT_NET:
            return 'cgnat'
    if ip.is_loopback:
        return 'loopback'
    if ip.is_link_local:
        return 'link_local'
    if ip.is_unspecified:
        return 'unspecified'
    if ip.is_multicast:
        return 'multicast'
    if ip.is_private:
        return 'private_rfc1918'
    if ip.is_reserved:
        return 'reserved'
    return 'non_public'


def resolve_public_ips(hostname, port=443, resolver=None):
    host = (hostname or '').strip().lower().strip('[]')
    if not host or host in ('localhost', 'localhost.localdomain') or host.endswith(('.localhost', '.local', '.internal')):
        raise ValueError(f'blocked non-public host: {hostname}')
    try:
        ip = ipaddress.ip_address(host)
        if not is_global_public_ip(ip, allow_fake_ip=False):
            raise ValueError(f'blocked non-public IP: {hostname} ({classify_non_public_ip(ip)})')
        return [str(ip)]
    except ValueError as err:
        if 'blocked non-public' in str(err):
            raise
    lookup = resolver or socket.getaddrinfo
    try:
        infos = lookup(host, int(port or 443), 0, socket.SOCK_STREAM)
    except OSError as err:
        raise ValueError(f'DNS resolution failed for {hostname}: {err}') from err
    if not infos:
        raise ValueError(f'DNS resolution returned no addresses for {hostname}')
    ips = []
    for info in infos:
        addr = info[4][0]
        clean = addr.split('%', 1)[0]
        try:
            ip = ipaddress.ip_address(clean)
        except ValueError as err:
            raise ValueError(f'invalid resolved IP {clean} for {hostname}') from err
        if not is_global_public_ip(ip, allow_fake_ip=True):
            raise ValueError(f'blocked non-public resolved IP {clean} ({classify_non_public_ip(ip)}) for {hostname}')
        if clean not in ips:
            ips.append(clean)
    return ips


class PinnedHTTPConnection(http.client.HTTPConnection):
    """HTTPConnection that resolves DNS once, validates every IP is public, and connects to the pinned IP."""

    def connect(self):
        ips = resolve_public_ips(self.host, self.port or 80)
        last_err = None
        for ip in ips:
            try:
                self.sock = socket.create_connection(
                    (ip, self.port), self.timeout, self.source_address
                )
                if self._tunnel_host:
                    self._tunnel()
                return
            except OSError as err:
                last_err = err
        if last_err is not None:
            raise last_err


class PinnedHTTPSConnection(http.client.HTTPSConnection):
    """HTTPSConnection that connects to a validated pinned IP while preserving TLS SNI and hostname verification."""

    def connect(self):
        ips = resolve_public_ips(self.host, self.port or 443)
        last_err = None
        raw_sock = None
        for ip in ips:
            try:
                raw_sock = socket.create_connection(
                    (ip, self.port), self.timeout, self.source_address
                )
                break
            except OSError as err:
                last_err = err
        if raw_sock is None:
            raise last_err or OSError(f'unable to connect to {self.host}')
        try:
            if self._tunnel_host:
                self.sock = raw_sock
                self._tunnel()
                server_hostname = self._tunnel_host
            else:
                server_hostname = self.host
            self.sock = self._context.wrap_socket(raw_sock, server_hostname=server_hostname)
        except BaseException:
            self.sock = None
            try:
                raw_sock.close()
            except OSError:
                pass
            raise


class PinnedHTTPHandler(urllib.request.HTTPHandler):
    def http_open(self, req):
        return self.do_open(PinnedHTTPConnection, req)


class PinnedHTTPSHandler(urllib.request.HTTPSHandler):
    def https_open(self, req):
        return self.do_open(PinnedHTTPSConnection, req, context=self._context)


class _PinnedRedirectHandler(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        orig_parts = urllib.parse.urlsplit(req.full_url)
        new_parts = urllib.parse.urlsplit(newurl)
        if new_parts.scheme.lower() not in ('http', 'https'):
            raise urllib.error.HTTPError(newurl, code, 'Blocked non-HTTP redirect', headers, fp)
        if orig_parts.scheme.lower() == 'https' and new_parts.scheme.lower() == 'http':
            raise urllib.error.HTTPError(newurl, code, 'HTTPS to HTTP redirect downgrade blocked', headers, fp)
        new_host = new_parts.hostname or ''
        try:
            resolve_public_ips(new_host, new_parts.port or (443 if new_parts.scheme.lower() == 'https' else 80))
        except ValueError as exc:
            raise urllib.error.HTTPError(newurl, code, str(exc) or 'Redirect to private or loopback host blocked', headers, fp) from exc
        redirected = super().redirect_request(req, fp, code, msg, headers, newurl)
        if redirected is not None and (orig_parts.scheme.lower(), orig_parts.netloc.lower()) != (new_parts.scheme.lower(), new_parts.netloc.lower()):
            for hdr in list(redirected.headers.keys()):
                if hdr.lower() in ('authorization', 'cookie', 'proxy-authorization'):
                    redirected.remove_header(hdr)
            for hdr in list(redirected.unredirected_hdrs.keys()):
                if hdr.lower() in ('authorization', 'cookie', 'proxy-authorization'):
                    redirected.unredirected_hdrs.pop(hdr, None)
        return redirected


def build_pinned_opener(*extra_handlers, context=None):
    has_redirect = any(isinstance(h, urllib.request.HTTPRedirectHandler) for h in extra_handlers)
    handlers = list(extra_handlers)
    if not has_redirect:
        handlers.append(_PinnedRedirectHandler())
    handlers.extend([PinnedHTTPHandler(), PinnedHTTPSHandler(context=context)])
    opener = urllib.request.build_opener(*handlers)
    for blocked_scheme in ('file', 'ftp'):
        opener.handle_open.pop(blocked_scheme, None)
    opener.handlers = [h for h in opener.handlers if not isinstance(h, (urllib.request.FileHandler, urllib.request.FTPHandler))]
    return opener
