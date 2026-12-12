"""Single source of truth shared with generated Foundation constants."""
import json
from urllib.parse import urlsplit
from pathlib import Path
REGISTRY=json.loads(Path(__file__).with_name('media-capabilities.json').read_text())
MPV_TRANSPORTS=frozenset(REGISTRY['mpvTransports'])
NETWORK_TRANSPORTS=frozenset(REGISTRY['networkTransports'])
CICADA_FORMATS=frozenset(REGISTRY['cicadaFormats'])
UNSUPPORTED_CONTAINERS=frozenset(REGISTRY['unsupportedContainers'])
UNSUPPORTED_VIDEO_CODECS=frozenset(REGISTRY['unsupportedVideoCodecs'])

AV_FORMATS=frozenset(REGISTRY['avFormats'])

# Protocol maturity table: verified / engine_dependent / experimental.
PROTOCOL_CAPABILITY_STATUSES=('verified','engine_dependent','experimental')
PROTOCOL_CAPABILITIES=dict(REGISTRY.get('protocolCapabilities',{}))

def protocol_capability(name):
    """Return the maturity status for a protocol identifier, or 'unknown'."""
    if not isinstance(name,str):return 'unknown'
    return PROTOCOL_CAPABILITIES.get(name.strip().lower(),'unknown')


# Complete media files only. Do not treat arbitrary wrapper query values or
# individual fMP4 fragments as self-contained playable URLs.
_DIRECT_SUFFIXES = ('.m3u8', '.mp4', '.flv', '.mpd', '.mkv', '.webm', '.m4v',
                    '.mov', '.ts', '.mp3', '.m4a', '.aac', '.flac', '.wav')


def is_direct_media_url(url):
    if not isinstance(url, str) or len(url) > 8192 or any(ord(c) <= 32 or ord(c) == 127 for c in url):
        return False
    try:
        parts = urlsplit(url)
        parts.port  # Reject malformed ports before selecting a direct route.
        if not parts.hostname or parts.username or parts.password:
            return False
        if parts.scheme in MPV_TRANSPORTS:
            return not parts.fragment and (bool(parts.port) or (parts.port is None and parts.scheme in ('rtsp','rtsps')))
        if parts.scheme in ('rtmp', 'rtmps'):
            return parts.scheme in NETWORK_TRANSPORTS
        return parts.scheme in ('http', 'https') and parts.path.lower().endswith(_DIRECT_SUFFIXES)
    except ValueError:
        return False
