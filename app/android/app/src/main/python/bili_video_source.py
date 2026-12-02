"""Resolve one public Bilibili part with the same extractor used by dsh-video-storyboard."""
import io
import json
import re

from yt_dlp import YoutubeDL
from yt_dlp.extractor.bilibili import BiliBiliIE
from yt_dlp.networking import Response
from yt_dlp.networking.exceptions import HTTPError, TransportError
from yt_dlp.utils import ExtractorError
from yt_dlp.utils.networking import HTTPHeaderDict


class MobileYoutubeDL(YoutubeDL):
    """Run the upstream extractor's metadata requests on the selected Android network."""
    def __init__(self, transport):
        self.transport = transport
        super().__init__({
            'noplaylist': True, 'quiet': True, 'no_warnings': True,
            'cachedir': False, 'extractor_retries': 0, 'geo_bypass': False,
        }, auto_init=False)

    def urlopen(self, request):
        if request.method != 'GET' or request.data is not None:
            raise TransportError('不支持的媒体资料请求')
        headers = HTTPHeaderDict(self.params['http_headers'], request.headers)
        try:
            reply = self.transport.get(request.url, headers.get('Referer', ''),
                                       headers.get('Accept', '*/*'), headers.get('Accept-Language', ''),
                                       headers.get('Origin', ''), headers['User-Agent'])
        except Exception as exc:
            raise TransportError('无法连接到 B 站播放页或资料服务', cause=exc) from exc
        response = Response(io.BytesIO(bytes(reply.getBody())), str(reply.getUrl()),
                            {'Content-Type': str(reply.getContentType())}, reply.getStatus())
        if response.status >= 400:
            raise HTTPError(response)
        return response


class SelectedPartIE(BiliBiliIE):
    resolved_cid = None

    def _get_chapters(self, aid, cid):
        # Upstream has resolved this exact page. The app already segments the video.
        self.resolved_cid = cid
        return []

    def extract_formats(self, play_info):
        formats = super().extract_formats(play_info)
        if not formats:
            return formats
        # Upstream emits primary URLs. Preserve the same track's first-party mirrors for resumption.
        dash = play_info.get('dash') or {}
        rows = list(dash.get('video') or []) + list(dash.get('audio') or []) + list(play_info.get('durl') or [])
        backups = {}
        for row in rows:
            primary = row.get('baseUrl') or row.get('base_url') or row.get('url')
            mirrors = row.get('backupUrl') or row.get('backup_url')
            if primary and isinstance(mirrors, list):
                backups[primary] = [url for url in mirrors if isinstance(url, str)]
        for fmt in formats:
            fmt['mirrors'] = backups.get(fmt.get('url'), [])
        return formats


def media_tracks(info, bvid, page, cid, resolved_cid, seconds):
    if (info.get('_type', 'video') != 'video' or info.get('id') != f'{bvid}_p{page}'
            or str(resolved_cid) != str(cid)):
        raise ValueError('播放页与所选分 P 不一致，或该分 P 不提供单条媒体轨')
    formats = [fmt for fmt in info.get('formats', []) if fmt.get('url') and not fmt.get('fragments')
               and not fmt.get('has_drm') and fmt.get('protocol', 'https') in ('http', 'https')]
    videos = [fmt for fmt in formats if fmt.get('vcodec') != 'none']
    audios = [fmt for fmt in formats if fmt.get('vcodec') == 'none']
    if not videos:
        raise ValueError('该分 P 未提供可读取的视频轨')

    def bandwidth(fmt):
        return fmt.get('tbr') or float('inf')

    def urls(fmt):
        result = []
        for url in [fmt['url'], *fmt.get('mirrors', [])] if fmt else []:
            if url.startswith('//'):
                url = 'https:' + url
            elif url.startswith('http://'):
                url = 'https://' + url[7:]
            if url.startswith('https://') and url not in result:
                result.append(url)
        return result

    def size(fmt):
        if not fmt:
            return None
        return fmt.get('filesize') or fmt.get('filesize_approx') or (
            round(fmt['tbr'] * 1000 / 8 * seconds) if fmt.get('tbr') and seconds > 0 else None)

    video = min(videos, key=lambda f: (not (f.get('vcodec') or '').lower().startswith(('avc', 'h264')), bandwidth(f)))
    audio = min(audios, key=lambda f: (not (f.get('acodec') or '').lower().startswith(('mp4a', 'aac')), bandwidth(f))) if audios else None
    if not urls(video):
        raise ValueError('该分 P 未提供可读取的视频轨')
    muxed = video.get('acodec') != 'none' and audio is None
    return {'video': urls(video), 'audio': urls(audio), 'muxed': muxed,
            'videoBytes': size(video), 'audioBytes': size(audio),
            'estimated': not (video.get('filesize') and (not audio or audio.get('filesize')))}


def resolve(transport, bvid, page, cid, seconds):
    if not re.fullmatch(r'BV[0-9A-Za-z]{10}', bvid) or page <= 0 or cid <= 0:
        return json.dumps({'error': '无效的视频或分 P'})
    url = f'https://www.bilibili.com/video/{bvid}/?p={page}'
    try:
        with MobileYoutubeDL(transport) as ydl:
            extractor = SelectedPartIE(ydl)
            info = extractor.extract(url)
            result = media_tracks(info, bvid, page, cid, extractor.resolved_cid, seconds)
    except ValueError as exc:
        # Only surface our own part selection errors, never a signed URL from a parser.
        message = str(exc)
        result = {'error': message if message in ('播放页与所选分 P 不一致，或该分 P 不提供单条媒体轨',
                                                   '该分 P 未提供可读取的视频轨') else '无法解析该分 P 的媒体资料'}
    except (ExtractorError, TransportError, HTTPError) as exc:
        cause = getattr(exc, 'cause', None) or exc
        status = getattr(cause, 'status', None)
        result = {'error': f'B 站播放页取址失败（HTTP {status}）' if isinstance(status, int)
                  else 'B 站播放页未能提供所选分 P 的公开媒体地址'}
    return json.dumps(result, ensure_ascii=False)
