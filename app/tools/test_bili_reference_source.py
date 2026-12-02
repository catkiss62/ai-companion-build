"""Offline regression for the pinned, unmodified upstream Bilibili extraction flow."""
import json
from pathlib import Path
import sys
import unittest
from urllib.parse import parse_qs, urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'android/app/src/main/python'))
from bili_video_source import media_tracks, resolve
from yt_dlp.utils.networking import std_headers

BV = 'BV17x411w7KC'
MEDIA = 'https://media.bilivideo.com'
PAGES = [{'page': 1, 'cid': 101, 'part': '上'}, {'page': 2, 'cid': 202, 'part': '下'}]


class Reply:
    def __init__(self, url, body, status=200):
        self.url, self.body, self.status = url, body, status

    def getStatus(self): return self.status
    def getUrl(self): return self.url
    def getBody(self): return self.body.encode()
    def getContentType(self): return 'text/html; charset=utf-8' if self.body.startswith('<') else 'application/json'


class Metadata:
    def __init__(self, deny=False, muxed=False, fragmented=False):
        self.deny, self.muxed, self.fragmented = deny, muxed, fragmented
        self.requests = []

    def get(self, url, *headers):
        parts = urlsplit(url)
        query = parse_qs(parts.query)
        self.requests.append((parts.path, query))
        assert headers[-1] == std_headers['User-Agent']
        if parts.hostname == 'www.bilibili.com' and parts.path == f'/video/{BV}/':
            if self.deny:
                return Reply(url, '', 403)
            data = {'videoData': {'bvid': BV, 'title': '片名', 'aid': 12, 'pages': PAGES}}
            return Reply(url, '<script>window.__INITIAL_STATE__=' + json.dumps(data) + ';</script>')
        if parts.path == '/x/player/pagelist':
            data = PAGES
        elif parts.path == '/x/web-interface/nav':
            data = {'wbi_img': {'img_url': 'https://i.hdslb.com/' + 'a' * 32 + '.png',
                                'sub_url': 'https://i.hdslb.com/' + 'b' * 32 + '.png'}}
        elif parts.path == '/x/player/wbi/playurl':
            assert query['cid'] == ['202']
            video = {'id': 16, 'baseUrl': MEDIA + '/p2', 'backupUrl': ['http://media.bilivideo.com/backup'],
                     'mimeType': 'video/mp4', 'bandwidth': 8000, 'codecs': 'avc1'}
            audio = {'id': 1, 'baseUrl': MEDIA + '/audio', 'mimeType': 'audio/mp4', 'bandwidth': 800,
                     'codecs': 'mp4a'}
            data = {'dash': {'video': [video], 'audio': [audio]}, 'timelength': 51000}
            if self.muxed:
                rows = [{'url': MEDIA + '/clip', 'size': 43210, 'length': 51000}]
                if self.fragmented:
                    rows.append({'url': MEDIA + '/clip2', 'size': 67, 'length': 500})
                data = {'durl': rows, 'timelength': 51000}
        else:
            raise AssertionError('unexpected metadata request: ' + parts.path)
        return Reply(url, json.dumps({'code': 0, 'data': data}))


class ReferenceTests(unittest.TestCase):
    def test_second_part_runs_real_extractor_and_keeps_same_track_mirror(self):
        http = Metadata()
        result = json.loads(resolve(http, BV, 2, 202, 51))
        self.assertEqual(result['video'], [MEDIA + '/p2', MEDIA + '/backup'])
        self.assertEqual(result['audio'], [MEDIA + '/audio'])
        self.assertEqual((result['videoBytes'], result['audioBytes'], result['estimated']), (51000, 5100, True))
        self.assertEqual(http.requests[0], (f'/video/{BV}/', {'p': ['2']}))
        self.assertIn('/x/player/wbi/playurl', [path for path, _ in http.requests])
        self.assertNotIn('/x/player/playurl', [path for path, _ in http.requests])

    def test_mismatched_selected_cid_and_wrong_page_are_rejected(self):
        self.assertIn('error', json.loads(resolve(Metadata(), BV, 2, 999, 51)))
        with self.assertRaises(ValueError):
            media_tracks({'id': BV + '_p1'}, BV, 2, 202, 202, 51)

    def test_muxed_file_preserves_exact_size_and_fragmented_video_is_rejected(self):
        result = json.loads(resolve(Metadata(muxed=True), BV, 2, 202, 51))
        self.assertEqual((result['muxed'], result['videoBytes'], result['estimated']), (True, 43210, False))
        self.assertIn('error', json.loads(resolve(Metadata(muxed=True, fragmented=True), BV, 2, 202, 51)))

    def test_http_denial_is_terminal_and_preserves_status(self):
        http = Metadata(deny=True)
        self.assertIn('403', json.loads(resolve(http, BV, 2, 202, 51))['error'])
        self.assertEqual(len(http.requests), 1)


if __name__ == '__main__':
    unittest.main()
