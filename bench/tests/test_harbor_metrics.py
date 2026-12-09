"""Metric math and an actual streaming HTTP relay; no paid providers."""
from __future__ import annotations

import http.client
import json
import socket
import ssl
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler
from pathlib import Path

from bench.harbor.profiling import (HOST_TRUST_BUNDLE, JUDGE_TOKEN_ENV, TRUST_BUNDLE, StreamMetrics,
                                    TimingRelay, relay_wiring, routed_config, usage_values)
from bench.harbor.smoke import harbor_command
from bench.harbor.bench import data
from bench.harbor.bench.workbench import Workbench
from bench.harbor.viewer import server
from bench.tests.http_fixture import BoundedThreadingHTTPServer as ThreadingHTTPServer
from bench.tests.test_harbor_viewer import _job, _trial, _write


def sse(value):
    return b'data: ' + json.dumps(value).encode() + b'\n\n'


class RelayWiringTest(unittest.TestCase):
    def test_without_relay_leaves_arguments_and_environment_unchanged(self):
        argv, apply_env = relay_wiring()
        env = {'OPENAI_API_KEY': 'host-key', 'SSL_CERT_FILE': '/host-ca.pem'}
        before = dict(env)
        apply_env(env)
        self.assertEqual(argv, [])
        self.assertEqual(env, before)

    def test_relay_without_judge_sets_only_agent_arguments(self):
        argv, apply_env = relay_wiring('https://relay.example:443', '/missing-ca.pem')
        env = {'OPENAI_API_KEY': 'host-key', 'SSL_CERT_FILE': '/host-ca.pem'}
        before = dict(env)
        apply_env(env)
        self.assertEqual(argv, ['--allow-agent-host', 'relay.example', '--ak',
                                'metrics_proxy=https://relay.example:443', '--ak', 'metrics_ca=/missing-ca.pem'])
        self.assertEqual(env, before)

    def test_judge_routes_and_environment_share_the_relay_certificate(self):
        judge = {'model': 'echo', 'env': {'api_key': 'OPENAI_API_KEY', 'base_url': 'OPENAI_BASE_URL',
                                        'model': 'JUDGE_MODEL', 'ca_file': 'JUDGE_CA'}}
        with tempfile.TemporaryDirectory() as directory:
            ca = Path(directory) / 'ca.pem'
            ca.write_text('test-relay-ca')
            argv, apply_env = relay_wiring('https://relay.example/', ca, judge, 'AGENT_KEY')
            self.assertFalse(ca.with_name(HOST_TRUST_BUNDLE).exists())
            env = {'OPENAI_API_KEY': 'host-key', 'OPENAI_BASE_URL': 'https://host.example',
                   'JUDGE_MODEL': 'host-model', 'AGENT_KEY': 'mcb-agent', JUDGE_TOKEN_ENV: 'mcb-judge'}
            apply_env(env)
            self.assertEqual(argv, ['--allow-agent-host', 'relay.example', '--ak',
                                    'metrics_proxy=https://relay.example/', '--ak', 'metrics_ca=' + str(ca),
                                    '--ve', 'OPENAI_API_KEY=${' + JUDGE_TOKEN_ENV + '}',
                                    '--ve', 'OPENAI_BASE_URL=https://relay.example/bench-judge/v1',
                                    '--ve', 'JUDGE_MODEL=echo', '--ve', 'JUDGE_CA=' + TRUST_BUNDLE])
            bundle = ca.with_name(HOST_TRUST_BUNDLE)
            self.assertEqual(env, {'AGENT_KEY': 'mcb-agent', JUDGE_TOKEN_ENV: 'mcb-judge',
                                   'SSL_CERT_FILE': str(bundle)})
            self.assertTrue(bundle.read_text().endswith('\ntest-relay-ca'))

    def test_each_judge_variable_preserves_a_shared_agent_key(self):
        judge = {'model': 'echo', 'env': {'api_key': 'OPENAI_API_KEY', 'base_url': 'OPENAI_BASE_URL',
                                        'model': 'JUDGE_MODEL'}}
        for key_env in judge['env'].values():
            with self.subTest(key_env=key_env):
                _, apply_env = relay_wiring(judge=judge, key_env=key_env)
                env = dict.fromkeys(judge['env'].values(), 'host-value')
                env[key_env] = 'mcb-agent'
                apply_env(env)
                self.assertEqual(env, {key_env: 'mcb-agent'})

    def test_ipv6_allowlist_uses_the_unbracketed_host(self):
        argv, _ = relay_wiring('https://[2001:db8::1]:42667')
        self.assertEqual(argv, ['--allow-agent-host', '2001:db8::1', '--ak',
                                'metrics_proxy=https://[2001:db8::1]:42667'])

    def test_smoke_preserves_its_command_with_and_without_an_ipv6_relay(self):
        options = {'harbor': 'harbor', 'bundle': Path('/bundle'), 'config': Path('/provider.json'),
                   'jobs_dir': Path('/jobs'), 'job_name': 'smoke'}
        base = harbor_command(**options)
        self.assertNotIn('--allow-agent-host', base)
        self.assertFalse(any(value.startswith(('metrics_ca=', 'metrics_proxy=')) for value in base))
        self.assertEqual(harbor_command(**options, metrics_proxy='https://[::1]:42667', metrics_ca='/ca.pem'),
                         base + ['--allow-agent-host', '::1', '--ak', 'metrics_proxy=https://[::1]:42667',
                                 '--ak', 'metrics_ca=/ca.pem'])


class StreamTest(unittest.TestCase):
    def test_invalid_usage_never_fabricates_token_counts(self):
        for value in (True, -1, float('nan'), float('inf'), 1.5, 1 << 10000):
            self.assertEqual(usage_values({'input_tokens': value, 'output_tokens': value}), {})
        self.assertEqual(usage_values({'input_tokens': 14.0})['input_tokens'], 14)

    def test_anthropic_cache_and_tool_first_token_ignore_pings_and_metadata(self):
        at = [0.0]
        metrics = StreamMetrics(lambda: at[0])
        at[0] = .1
        metrics.feed(sse({'type': 'ping'}))
        at[0] = .2
        metrics.feed(sse({'type': 'message_start', 'message': {'usage': {
            'input_tokens': 10, 'cache_read_input_tokens': 20, 'cache_creation_input_tokens': 5}}}))
        self.assertIsNone(metrics.first)
        at[0] = .5
        metrics.feed(sse({'type': 'content_block_start', 'content_block': {'type': 'tool_use', 'name': 'Bash'}}))
        at[0] = 1.5
        metrics.feed(sse({'type': 'message_delta', 'usage': {'output_tokens': 100}}))
        metrics.feed(sse({'type': 'message_stop'}))
        at[0] = 2.0
        result = metrics.finish(200, True)
        self.assertEqual((result['input_tokens'], result['output_tokens']), (35, 100))
        self.assertEqual((result['ttft_ms'], result['generation_ms']), (500, 1500))
        self.assertTrue(result['complete'])

    def test_openai_and_responses_usage_do_not_double_count_cache(self):
        self.assertEqual(usage_values({'prompt_tokens': 100, 'completion_tokens': 20,
                                      'prompt_tokens_details': {'cached_tokens': 90}})['input_tokens'], 100)
        self.assertEqual(usage_values({'input_tokens': 100, 'output_tokens': 20,
                                      'input_tokens_details': {'cached_tokens': 90}})['input_tokens'], 100)
        for first, final in [
            ({'choices': [{'delta': {'reasoning_content': 'thinking'}}]},
             {'choices': [{'finish_reason': 'stop'}], 'usage': {'prompt_tokens': 100, 'completion_tokens': 20}}),
            ({'type': 'response.function_call_arguments.delta', 'delta': '{'},
             {'type': 'response.completed', 'response': {'usage': {'input_tokens': 100, 'output_tokens': 20}}}),
        ]:
            now = [0.0]
            metrics = StreamMetrics(lambda: now[0])
            now[0] = .25
            metrics.feed(sse(first)[:7])
            metrics.feed(sse(first)[7:])
            now[0] = 1
            metrics.feed(sse(final))
            result = metrics.finish(200, True)
            self.assertEqual(result['ttft_ms'], 250)
            self.assertEqual(result['output_tokens'], 20)
            self.assertTrue(result['complete'])

    def test_truncated_and_error_streams_do_not_become_successful_samples(self):
        metrics = StreamMetrics()
        metrics.feed(sse({'choices': [{'delta': {'content': 'partial'}}]}))
        self.assertFalse(metrics.finish(200, True)['complete'])
        metrics.feed(sse({'type': 'error', 'error': {'message': 'failed'}}))
        metrics.feed(b'data: [DONE]\n\n')
        self.assertFalse(metrics.finish(200, True)['complete'])


class RelayTest(unittest.TestCase):
    def test_prefixed_upstream_preserves_fixed_endpoints_and_credentials(self):
        seen = []

        class Provider(BaseHTTPRequestHandler):
            def do_GET(self):
                self.reply()

            def do_POST(self):
                self.reply()

            def reply(self):
                body = self.rfile.read(int(self.headers.get('Content-Length', '0')))
                seen.append((self.command, self.path, self.headers['Authorization'], body))
                self.send_response(200)
                self.send_header('Content-Length', '2')
                self.end_headers()
                self.wfile.write(b'{}')

            def log_message(self, *_args):
                pass

        upstream = ThreadingHTTPServer(('127.0.0.1', 0), Provider)
        threading.Thread(target=upstream.serve_forever, daemon=True).start()
        self.addCleanup(upstream.server_close)
        self.addCleanup(upstream.shutdown)
        for base in ('/h200-glm', '/h200-glm/v1'):
            for model_gateway in (False, True):
                with self.subTest(base=base, model_gateway=model_gateway), tempfile.TemporaryDirectory() as temp, TimingRelay(
                        f'http://127.0.0.1:{upstream.server_port}' + base, 'private-key', temp,
                        bind='127.0.0.1', record=False, model_gateway=model_gateway) as relay:
                    root = relay.url + ('' if model_gateway else '/task__one')
                    for endpoint in ('/models', '/messages', '/chat/completions', '/responses'):
                        body = None if endpoint == '/models' else b'{"input":"echo"}'
                        request = urllib.request.Request(root + '/v1' + endpoint, data=body,
                                                         headers={'Authorization': 'Bearer ' + relay.token})
                        with urllib.request.urlopen(request, timeout=5) as response:
                            self.assertEqual(response.read(), b'{}')
                        self.assertEqual(seen[-1], ('GET' if body is None else 'POST',
                                                  '/h200-glm/v1' + endpoint, 'Bearer private-key', body or b''))
                    reached = len(seen)
                    for path in ('/h200-glm/v1/responses', '/v1/../responses', '/v1/%2e%2e/responses', '/v1/files'):
                        request = urllib.request.Request(root + path, data=b'{}',
                                                         headers={'Authorization': 'Bearer ' + relay.token})
                        with self.assertRaises(urllib.error.HTTPError) as caught:
                            urllib.request.urlopen(request, timeout=5).close()
                        self.assertEqual(caught.exception.code, 404)
                        caught.exception.close()
                    self.assertEqual(len(seen), reached)

    def test_idle_tls_connection_does_not_block_other_trials_or_shutdown(self):
        with tempfile.TemporaryDirectory() as temp:
            relay = TimingRelay('http://127.0.0.1:1', 'test-key', temp, bind='127.0.0.1', tls=True)
            with relay:
                with socket.create_connection(relay.server.server_address, timeout=3) as idle:
                    context = ssl.create_default_context(cafile=str(relay.ca_path))
                    with self.assertRaises(urllib.error.HTTPError) as caught:
                        urllib.request.urlopen(relay.url + '/missing', context=context, timeout=3)
                    self.assertEqual(caught.exception.code, 404)
                    caught.exception.close()
                    # Leave the idle peer connected while shutting down.
                    relay.server.shutdown()
                    idle.shutdown(socket.SHUT_RDWR)

    def test_the_relay_serves_a_leaf_certificate_its_ca_signed(self):
        with tempfile.TemporaryDirectory() as temp:
            relay = TimingRelay('http://127.0.0.1:1', 'test-key', temp, bind='127.0.0.1', tls=True)
            with relay:
                context = ssl.create_default_context(cafile=str(relay.ca_path))
                with socket.create_connection(relay.server.server_address, timeout=3) as raw, \
                        context.wrap_socket(raw, server_hostname='127.0.0.1') as tls:
                    served = Path(temp) / 'served.pem'
                    served.write_text(ssl.DER_cert_to_PEM_cert(tls.getpeercert(binary_form=True)))
                constraints = subprocess.run(['openssl', 'x509', '-in', str(served), '-noout', '-text'],
                                             capture_output=True, text=True, check=True).stdout
                self.assertIn('CA:FALSE', constraints)
                verified = subprocess.run(['openssl', 'verify', '-x509_strict', '-purpose', 'sslserver',
                                           '-CAfile', str(relay.ca_path), str(served)], capture_output=True, text=True)
                self.assertEqual(verified.returncode, 0, verified.stdout + verified.stderr)
                relay.server.shutdown()

    def test_upstream_connections_go_through_the_connect_hook_and_keep_the_host_name(self):
        from bench.harbor.bench import egress
        seen = []

        class Provider(BaseHTTPRequestHandler):
            protocol_version = 'HTTP/1.1'

            def do_GET(self):
                seen.append((self.headers['Host'], self.headers['Authorization']))
                self.send_response(200)
                self.send_header('Content-Length', '2')
                self.end_headers()
                self.wfile.write(b'{}')

            def log_message(self, *_args):
                pass

        upstream = ThreadingHTTPServer(('127.0.0.1', 0), Provider)
        threading.Thread(target=upstream.serve_forever, daemon=True).start()
        self.addCleanup(upstream.server_close)
        self.addCleanup(upstream.shutdown)
        port = upstream.server_port
        target = f'http://gw.example:{port}'

        def to_upstream(address, timeout=None, source_address=None):
            self.assertEqual(address, ('gw.example', port))
            return socket.create_connection(('127.0.0.1', port), timeout)

        def resolves_here(host, port, *_args):
            return [(socket.AF_INET, socket.SOCK_STREAM, 6, '', ('127.0.0.1', port))]

        def checked(address, timeout=None, source_address=None):
            return egress.connect_not_local(address, timeout, source_address, resolve=resolves_here)

        for connect, reached in ((to_upstream, True), (checked, False)):
            with self.subTest(reached=reached), tempfile.TemporaryDirectory() as temp, TimingRelay(
                    target, 'private-key', temp, bind='127.0.0.1', record=False, connect=connect) as relay:
                seen.clear()
                request = urllib.request.Request(relay.url + '/t/v1/models', headers={'Authorization': 'Bearer ' + relay.token})
                if reached:
                    with urllib.request.urlopen(request, timeout=5) as response:
                        self.assertEqual(response.read(), b'{}')
                    self.assertEqual(seen, [(f'gw.example:{port}', 'Bearer private-key')])
                else:
                    with self.assertRaises((urllib.error.URLError, ConnectionError, http.client.HTTPException)):
                        urllib.request.urlopen(request, timeout=5).close()
                    self.assertEqual(seen, [])

    def test_real_stream_is_preserved_and_numeric_sidecar_has_no_secrets(self):
        chunks = [sse({'type': 'ping'}), sse({'type': 'message_start', 'message': {'usage': {'input_tokens': 50}}}),
                  sse({'type': 'content_block_delta', 'delta': {'text': 'private-output'}}),
                  sse({'type': 'message_delta', 'usage': {'output_tokens': 20}}), sse({'type': 'message_stop'})]
        seen = []

        class Provider(BaseHTTPRequestHandler):
            def do_POST(self):
                seen.append((self.path, self.headers['Authorization'], self.rfile.read(int(self.headers['Content-Length']))))
                self.send_response(200)
                self.send_header('Content-Type', 'text/event-stream')
                self.send_header('Content-Length', str(sum(map(len, chunks))))
                self.end_headers()
                for chunk in chunks:
                    time.sleep(.02)
                    self.wfile.write(chunk)
                    self.wfile.flush()

            def log_message(self, *_args):
                pass

        upstream = ThreadingHTTPServer(('127.0.0.1', 0), Provider)
        threading.Thread(target=upstream.serve_forever, daemon=True).start()
        self.addCleanup(upstream.server_close)
        self.addCleanup(upstream.shutdown)
        with tempfile.TemporaryDirectory() as temp, TimingRelay(
                f'http://127.0.0.1:{upstream.server_port}', 'private-key', temp, bind='127.0.0.1') as relay:
            # The container presents only the relay's placeholder.
            self.assertTrue(relay.token.startswith('mcb-'))
            request = urllib.request.Request(relay.url + '/task__one/v1/messages', data=b'{"private":"input"}',
                                             headers={'Authorization': 'Bearer ' + relay.token, 'Content-Type': 'application/json'})
            with urllib.request.urlopen(request, timeout=5) as response:
                self.assertEqual(response.read(), b''.join(chunks))
            deadline = time.monotonic() + 2
            path = Path(temp) / 'task__one.jsonl'
            while True:
                try:
                    metric = json.loads(path.read_text())
                    break
                except (OSError, ValueError):
                    if time.monotonic() >= deadline:
                        raise
                    time.sleep(.01)
            self.assertTrue(metric['complete'])
            self.assertGreater(metric['ttft_ms'], 30)
            self.assertLess(metric['ttft_ms'], metric['duration_ms'])
            self.assertEqual((metric['input_tokens'], metric['output_tokens']), (50, 20))
            self.assertEqual(seen, [('/v1/messages', 'Bearer private-key', b'{"private":"input"}')])
            text = path.read_text()
            for secret in ('private-key', 'private-output', '"private"', relay.token):
                self.assertNotIn(secret, text)
            # No header, the real key itself, or a wrong placeholder: refused
            # by the relay, never forwarded.
            for headers in ({}, {'Authorization': 'Bearer private-key'},
                            {'Authorization': 'Bearer mcb-other-' + 'x' * 43}):
                with self.assertRaises(urllib.error.HTTPError) as caught:
                    urllib.request.urlopen(urllib.request.Request(relay.url + '/task__one/v1/messages', data=b'{}',
                                                                  headers=headers))
                self.assertEqual(caught.exception.code, 401)
                caught.exception.close()
            self.assertEqual(len(seen), 1)

    def test_custom_header_route_replaces_the_placeholder_and_metrics_off_still_proxies(self):
        seen = []

        class Provider(BaseHTTPRequestHandler):
            def do_POST(self):
                self.rfile.read(int(self.headers['Content-Length']))
                seen.append((self.headers.get('x-api-key'), self.headers.get('Authorization')))
                body = sse({'type': 'message_stop'})
                self.send_response(200)
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_args):
                pass

        upstream = ThreadingHTTPServer(('127.0.0.1', 0), Provider)
        threading.Thread(target=upstream.serve_forever, daemon=True).start()
        self.addCleanup(upstream.server_close)
        self.addCleanup(upstream.shutdown)
        with tempfile.TemporaryDirectory() as temp, TimingRelay(
                f'http://127.0.0.1:{upstream.server_port}', 'real-provider-key', Path(temp) / 'metrics',
                bind='127.0.0.1', auth_header='x-api-key', auth_prefix='', token='mcb-run-placeholder',
                record=False) as relay:
            request = urllib.request.Request(relay.url + '/task__one/v1/messages', data=b'{}',
                                             headers={'x-api-key': 'mcb-run-placeholder'})
            with urllib.request.urlopen(request, timeout=5) as response:
                response.read()
            self.assertEqual(seen, [('real-provider-key', None)])
            self.assertFalse((Path(temp) / 'metrics').exists())

    def test_judge_placeholder_reaches_only_chat_completions_on_its_route(self):
        seen = []

        class Gateway(BaseHTTPRequestHandler):
            def do_POST(self):
                seen.append((self.path, self.headers['Authorization'],
                             json.loads(self.rfile.read(int(self.headers['Content-Length'])))))
                body = json.dumps({'choices': [{'message': {'content': 'yes'}}]}).encode()
                self.send_response(200)
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_args):
                pass

        upstream = ThreadingHTTPServer(('127.0.0.1', 0), Gateway)
        threading.Thread(target=upstream.serve_forever, daemon=True).start()
        self.addCleanup(upstream.server_close)
        self.addCleanup(upstream.shutdown)
        with self.assertRaises(ValueError):
            TimingRelay('http://127.0.0.1:1', 'k', '/nonexistent', bind='127.0.0.1', token='mcb-same',
                        judge_token='mcb-same')
        with tempfile.TemporaryDirectory() as temp, TimingRelay(
                f'http://127.0.0.1:{upstream.server_port}', 'agent-key', temp, bind='127.0.0.1',
                token='mcb-agent', judge_token='mcb-judge', judge_credential='judge-group-key') as relay:
            def post(path, token):
                request = urllib.request.Request(relay.url + path, data=b'{"model":"glm-5.3-flash"}',
                                                 headers={'Authorization': 'Bearer ' + token})
                try:
                    with urllib.request.urlopen(request, timeout=5) as response:
                        response.read()
                        return response.status
                except urllib.error.HTTPError as exc:
                    exc.close()
                    return exc.code
            self.assertEqual(post('/bench-judge/v1/chat/completions', 'mcb-judge'), 200)
            # The judge's token is for its route and endpoint only; the
            # agent's token never reaches the judge route.
            self.assertEqual(post('/bench-judge/v1/messages', 'mcb-judge'), 403)
            self.assertEqual(post('/task__one/v1/chat/completions', 'mcb-judge'), 403)
            self.assertEqual(post('/bench-judge/v1/chat/completions', 'mcb-agent'), 403)
            self.assertEqual(post('/bench-judge/v1/chat/completions', 'judge-group-key'), 401)
            self.assertEqual(post('/task__one/v1/chat/completions', 'mcb-agent'), 200)
            self.assertEqual(seen, [('/v1/chat/completions', 'Bearer judge-group-key', {'model': 'glm-5.3-flash'}),
                                    ('/v1/chat/completions', 'Bearer agent-key', {'model': 'glm-5.3-flash'})])
            # Only the agent's request is a metric sample.
            time.sleep(.1)
            self.assertEqual(sorted(p.name for p in Path(temp).iterdir()), ['task__one.jsonl'])


class RouteTest(unittest.TestCase):
    def test_only_routes_the_relay_can_forward_are_launchable(self):
        from bench.harbor.profiling import route_problem, upstream_for
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / 'provider.json'

            def problem(provider):
                path.write_text(json.dumps({'custom_providers': {'p': provider}}))
                return route_problem({'auth_mode': 'provider', 'model': 'p/m', 'provider_config': str(path)})

            good = {'channels': [{'id': 'a', 'protocol': 'openai_chat', 'base_url': 'https://h.example/v1'}]}
            self.assertIsNone(problem(good))
            self.assertEqual(upstream_for({'auth_mode': 'provider', 'model': 'p/m', 'provider_config': str(path)}),
                             'https://h.example/v1')
            self.assertIsNone(problem({'channels': [
                {'protocol': 'openai_responses', 'base_url': 'https://h.example/h200-glm/v1'},
                {'protocol': 'anthropic_messages', 'base_url': 'https://h.example/h200-glm'}]}))
            self.assertIn('路径前缀', problem({'channels': [
                {'protocol': 'openai_chat', 'base_url': 'https://h.example/first/v1'},
                {'protocol': 'openai_responses', 'base_url': 'https://h.example/second/v1'}]}))
            for target in ('https://h.example/a/../v1', 'https://h.example/%2e%2e/v1',
                           'https://h.example/a//v1', 'https://u:p@h.example/v1', 'https://h.example/v1?token=x'):
                with self.subTest(target=target):
                    self.assertIn('base_url', problem({'channels': [{'protocol': 'openai_responses', 'base_url': target}]}))
            self.assertIn('channels', problem({}))
            self.assertIn('base_url', problem({'channels': [{'protocol': 'openai_chat', 'base_url': 'https://h.example/api/v4'}]}))
            self.assertIn('协议', problem({'channels': [{'protocol': 'gemini', 'base_url': 'https://h.example'}]}))
            self.assertIn('认证', problem({**good, 'auth': {'kind': 'oauth'}}))
            self.assertIn('不同的主机', problem({'channels': good['channels'] + [
                {'protocol': 'openai_chat', 'base_url': 'https://other.example'}]}))
            self.assertIn('provider-config', route_problem({'auth_mode': 'provider', 'model': 'p/m'}))
            self.assertIsNone(route_problem({'auth_mode': 'metask', 'model': 'metask/x'}))

    def test_route_rewrite_preserves_model_protocol_and_original_configuration(self):
        original = {'custom_providers': {'p': {'channels': [{'protocol': 'openai_responses', 'base_url': 'https://provider.example/v1'}]}}}
        changed = routed_config(original, 'p', 'http://172.17.0.1:1234', 'task__one')
        channel = changed['custom_providers']['p']['channels'][0]
        self.assertEqual(channel['base_url'], 'http://172.17.0.1:1234/task__one/v1')
        self.assertEqual(channel['protocol'], 'openai_responses')
        self.assertEqual(original['custom_providers']['p']['channels'][0]['base_url'], 'https://provider.example/v1')

    def test_prefixed_routes_use_canonical_container_endpoints(self):
        from bench.harbor.command import HARNESSES, relay_base_url

        original = {'custom_providers': {'p': {'channels': [
            {'protocol': 'openai_chat', 'base_url': 'https://provider.example/h200-glm/v1'},
            {'protocol': 'openai_responses', 'base_url': 'https://provider.example/h200-glm/v1'},
            {'protocol': 'anthropic_messages', 'base_url': 'https://provider.example/h200-glm'}]}}}
        changed = routed_config(original, 'p', 'http://172.17.0.1:1234', 'task__one')
        self.assertEqual([c['base_url'] for c in changed['custom_providers']['p']['channels']],
                         ['http://172.17.0.1:1234/task__one/v1', 'http://172.17.0.1:1234/task__one/v1',
                          'http://172.17.0.1:1234/task__one'])
        for harness, entry in HARNESSES.items():
            with self.subTest(harness=harness):
                channel = next(c for c in changed['custom_providers']['p']['channels'] if c['protocol'] == entry['protocol'])
                self.assertEqual(relay_base_url('http://172.17.0.1:1234/', 'task__one', harness), channel['base_url'])
        self.assertEqual(original['custom_providers']['p']['channels'][0]['base_url'],
                         'https://provider.example/h200-glm/v1')


class MetricProjectionTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.job = _job(self.root, 'metrics-job', 'metask/model', 2)

    def test_first_attempt_does_not_count_later_full_score(self):
        first = _trial(self.job, 'same__first', reward=0)
        second = _trial(self.job, 'same__second', reward=1)
        doc = data.read_json(second / 'result.json')
        doc['started_at'] = '2026-11-16T09:00:00Z'
        _write(second / 'result.json', doc)
        _trial(self.job, 'other__one', reward=1)
        _trial(self.job, 'infra__one', exception='VerifierTimeoutError')
        view = data.job_view(self.job)
        s = view['summary']
        self.assertEqual((s['first_passed'], s['first_valid'], s['first_invalid']), (1, 2, 1))
        self.assertEqual(s['first_pass_rate'], .5)
        self.assertAlmostEqual(s['pass_rate'], 2 / 3)
        self.assertAlmostEqual(s['one_shot_pass_rate'], 2 / 3)
        rows = {r['trial']: r for r in view['rows']}
        self.assertTrue(rows[first.name]['first_attempt'])
        self.assertFalse(rows[second.name]['first_attempt'])

    def test_usage_initial_input_weighted_tps_and_ttft_reach_http_and_csv(self):
        trial = _trial(self.job, 'one__aaa', reward=1)
        document = data.read_json(trial / 'result.json')
        document['agent_result'].update(n_input_tokens=1920, n_output_tokens=100)
        _write(trial / 'result.json', document)
        _write(trial / 'agent/metacodes-output.jsonl', '\n'.join(json.dumps(v) for v in [
            {'type': 'usage', 'input_tokens': 100, 'cache_read_input_tokens': 800, 'cache_creation_input_tokens': 20, 'output_tokens': 10},
            {'type': 'result', 'stop_reason': 'end_turn', 'text': 'done'}]))
        _write(self.job / '.bench-metrics/one__aaa.jsonl', '\n'.join(json.dumps(v) for v in [
            {'request': 1, 'complete': True, 'input_tokens': 920, 'output_tokens': 10, 'ttft_ms': 100, 'generation_ms': 1000},
            {'request': 2, 'complete': True, 'input_tokens': 1000, 'output_tokens': 90, 'ttft_ms': 300, 'generation_ms': 3000}]))
        view = data.job_view(self.job)
        row, summary = view['rows'][0], view['summary']
        self.assertEqual(row['total_tokens'], 2020)
        self.assertEqual(row['initial_input_tokens'], 920)
        self.assertEqual(row['tps'], 25)  # 100 / 4, not mean(10/1, 90/3)
        self.assertEqual(row['ttft_ms'], 200)
        self.assertEqual(row['ttft_p95_ms'], 290)
        self.assertEqual(summary['initial_input_tokens_mean'], 920)
        self.assertIn('initial_input_tokens', data.job_csv(view).splitlines()[0])
        http = server.make_server(Workbench(data.Library([self.root])), '127.0.0.1', 0)
        threading.Thread(target=http.serve_forever, daemon=True).start()
        self.addCleanup(http.server_close)
        self.addCleanup(http.shutdown)
        with urllib.request.urlopen(f'http://127.0.0.1:{http.server_port}/api/jobs') as response:
            result = json.load(response)
        self.assertEqual(result['summary']['tps'], 25)
        self.assertEqual(result['storage']['jobs_dirs'], [str(self.root.resolve())])

    def test_historical_usage_is_recovered_but_missing_timing_stays_unknown(self):
        trial = _trial(self.job, 'old__aaa', reward=1)
        path = trial / 'agent/metacodes-output.jsonl'
        text = path.read_text()
        path.write_text(json.dumps({'type': 'usage', 'input_tokens': 100, 'cache_read_input_tokens': 800,
                                    'cache_creation_input_tokens': 20, 'output_tokens': 10}) + '\n' + text)
        row = data.trial_row(trial)
        self.assertEqual(row['initial_input_tokens'], 920)
        self.assertIsNone(row['ttft_ms'])
        self.assertIsNone(row['tps'])
        self.assertEqual(row['requests'], 0)

    def test_global_metrics_pool_requests_without_deduplicating_tasks_between_jobs(self):
        _trial(self.job, 'same__first', reward=1)
        _write(self.job / '.bench-metrics/same__first.jsonl', json.dumps(
            {'request': 1, 'complete': True, 'output_tokens': 10, 'ttft_ms': 100, 'generation_ms': 1000}))
        other = _job(self.root, 'other-model', 'other/model', 1)
        _trial(other, 'same__second', reward=1)
        _write(other / '.bench-metrics/same__second.jsonl', '\n'.join(json.dumps(v) for v in [
            {'request': 1, 'complete': True, 'output_tokens': 30, 'ttft_ms': 300, 'generation_ms': 3000},
            {'request': 2, 'complete': True, 'output_tokens': 60, 'ttft_ms': 500, 'generation_ms': 1000}]))
        summary = data.merge_summaries([data.job_view(self.job)['summary'], data.job_view(other)['summary']])
        self.assertEqual(summary['first_valid'], 2)
        self.assertEqual(summary['tps'], 20)  # 100 tokens / 5 seconds
        self.assertEqual(summary['ttft_ms'], 300)

    def test_cost_and_effort_metrics_average_per_task_and_pool_across_jobs(self):
        _trial(self.job, 'a__1', reward=1)
        _trial(self.job, 'a__2', reward=0)
        _trial(self.job, 'b__1', reward=0)
        _trial(self.job, 'c__1', exception='VerifierTimeoutError')
        rows = data.job_view(self.job)['rows']
        priced = {'a__1': (1.0, 10, 4), 'a__2': (3.0, 30, 12), 'b__1': (4.0, 40, 16), 'c__1': (9.0, 90, 36)}
        for row in rows:
            row['cost_usd'], row['turns'], row['tool_calls'] = priced[row['trial']]
        s = data.summarize(rows)
        self.assertEqual((s['tasks_solved'], s['tasks_attempted']), (1, 2))
        self.assertEqual(s['cost_per_task'], 3.0)  # mean of task a (2.0) and task b (4.0); invalid c excluded
        self.assertAlmostEqual(s['cost_per_pass'], 12.0)  # (2.0 + 4.0) / (1/2 + 0) passes over the same priced tasks
        self.assertAlmostEqual(s['non_pass_cost_share'], 7 / 8)
        self.assertEqual((s['turns_per_pass'], s['tool_calls_per_pass']), (10, 4))
        low, high = s['pass_rate_ci95']
        self.assertAlmostEqual(low, 0.0615, places=4)
        self.assertAlmostEqual(high, 0.7923, places=4)

        merged = data.merge_summaries([s, s])
        self.assertEqual((merged['tasks_solved'], merged['tasks_attempted']), (2, 4))
        self.assertEqual(merged['cost_per_task'], 3.0)
        self.assertAlmostEqual(merged['non_pass_cost_share'], 7 / 8)
        self.assertLess(merged['pass_rate_ci95'][1] - merged['pass_rate_ci95'][0], high - low)

    def test_first_attempt_order_compares_timestamp_offsets_as_instants(self):
        _trial(self.job, 'same__a', reward=1)
        b = _trial(self.job, 'same__b', reward=0)
        document = data.read_json(b / 'result.json')
        document['started_at'] = '2026-11-16T09:00:00+02:00'  # 07:00 UTC, before a
        _write(b / 'result.json', document)
        self.assertEqual(data.job_view(self.job)['summary']['first_pass_rate'], 0)

    def test_killed_trial_preserves_partial_usage_instead_of_fabricated_zero(self):
        trial = _trial(self.job, 'killed__aaa', reward=0)
        _write(trial / 'agent/metacodes-output.jsonl', json.dumps({'type': 'usage', 'input_tokens': 100,
                'cache_read_input_tokens': 800, 'output_tokens': 20}))
        row = data.trial_row(trial)
        self.assertTrue(row['tokens_partial'])
        self.assertEqual(row['total_tokens'], 920)

    def test_unbiased_pass_at_k_and_pass_pow_k_with_exact_pooling(self):
        for i, reward in enumerate([1, 0, 1, 0], 1):
            _trial(self.job, f'a__{i}', reward=reward)
        for i in (1, 2):
            _trial(self.job, f'b__{i}', reward=1)
        _trial(self.job, 'c__1', reward=0)
        s1 = data.job_view(self.job)['summary']
        self.assertEqual(s1['multi_attempt_tasks'], 2)
        self.assertAlmostEqual(s1['task_pass_rate'], (0.5 + 1.0 + 0.0) / 3)
        self.assertAlmostEqual(s1['pass_at_k']['2'], ((5 / 6) + 1.0) / 2)
        self.assertAlmostEqual(s1['pass_pow_k']['2'], ((1 / 6) + 1.0) / 2)
        self.assertEqual(s1['stability_coverage']['2'], 2)
        self.assertAlmostEqual(s1['pass_at_k']['4'], 1.0)
        self.assertAlmostEqual(s1['pass_pow_k']['4'], 0.0)
        self.assertEqual(s1['stability_coverage']['4'], 1)

        other = _job(self.root, 'other-stab', 'test/model', 1)
        _trial(other, 'd__1', reward=0)
        _trial(other, 'd__2', reward=0)
        s2 = data.job_view(other)['summary']
        merged = data.merge_summaries([s1, s2])
        self.assertEqual(merged['stability_coverage']['2'], 3)
        self.assertAlmostEqual(merged['pass_at_k']['2'], ((5 / 6) + 1.0 + 0.0) / 3)
        self.assertAlmostEqual(merged['pass_pow_k']['2'], ((1 / 6) + 1.0 + 0.0) / 3)

        single = _job(self.root, 'single-attempt', 'test/model', 1)
        _trial(single, 'only__1', reward=1)
        s_single = data.job_view(single)['summary']
        self.assertEqual(s_single['multi_attempt_tasks'], 0)
        self.assertEqual(s_single['pass_at_k'], {})
        self.assertEqual(s_single['pass_pow_k'], {})

    def test_trajectory_tool_accuracy_redundancy_recovery_and_distribution_quantiles(self):
        t1 = _trial(self.job, 'fix__1', reward=1)
        steps1 = [
            {
                'step_id': 1, 'source': 'agent',
                'tool_calls': [{'tool_call_id': 'c1', 'function_name': 'read_file', 'arguments': {'b': 2, 'a': 1}}],
                'observation': {'results': [{'source_call_id': 'c1', 'content': 'Validation error: invalid parameter', 'is_error': True}]},
            },
            {
                'step_id': 2, 'source': 'agent',
                'tool_calls': [{'tool_call_id': 'c2', 'function_name': 'read_file', 'arguments': {'a': 1, 'b': 2}}],
                'observation': {'results': [{'source_call_id': 'c2', 'content': 'ok', 'is_error': False}]},
            },
            {
                'step_id': 3, 'source': 'agent',
                'tool_calls': [{'tool_call_id': 'c3', 'function_name': 'bash', 'arguments': {'command': 'pytest'}}],
                'observation': {'results': [{'source_call_id': 'c3', 'content': 'exit code 1', 'is_error': True}]},
            },
            {
                'step_id': 4, 'source': 'agent',
                'tool_calls': [{'tool_call_id': 'c4', 'function_name': 'bash', 'arguments': {'command': 'pytest -k ok'}}],
                'observation': {'results': [{'source_call_id': 'c4', 'content': 'passed', 'is_error': False}]},
            },
        ]
        _write(t1 / 'agent/trajectory.json', {'steps': steps1})

        t2 = _trial(self.job, 'fix__2', reward=0)
        steps2 = [
            {
                'step_id': 1, 'source': 'agent',
                'tool_calls': [{'tool_call_id': 'u1', 'function_name': 'edit_file', 'arguments': {'path': 'a.py'}}],
                'observation': {'results': [{'source_call_id': 'u1', 'content': 'missing required field old_string', 'is_error': True}]},
            },
            {'step_id': 2, 'source': 'agent', 'message': 'thinking'},
            {'step_id': 3, 'source': 'agent', 'message': 'still thinking'},
            {'step_id': 4, 'source': 'agent', 'message': 'too late'},
            {
                'step_id': 5, 'source': 'agent',
                'tool_calls': [{'tool_call_id': 'u2', 'function_name': 'read_file', 'arguments': {'path': 'a.py'}}],
                'observation': {'results': [{'source_call_id': 'u2', 'content': 'ok', 'is_error': False}]},
            },
        ]
        _write(t2 / 'agent/trajectory.json', {'steps': steps2})

        r1 = data.trial_row(t1)
        self.assertEqual(r1['tool_exec_total'], 4)
        self.assertEqual(r1['tool_exec_errors'], 2)
        self.assertEqual(r1['tool_usage_errors'], 1)
        self.assertEqual(r1['tool_command_exit_errors'], 1)
        self.assertEqual(r1['redundant_tool_calls'], 1)
        self.assertEqual(r1['tool_error_opportunities'], 2)
        self.assertEqual(r1['tool_error_recoveries'], 2)
        self.assertAlmostEqual(r1['tool_success_rate'], 0.5)
        self.assertAlmostEqual(r1['tool_accuracy_rate'], 0.75)
        self.assertAlmostEqual(r1['redundant_tool_call_rate'], 0.25)
        self.assertAlmostEqual(r1['tool_error_recovery_rate'], 1.0)

        detail1 = data.trial_detail(t1)
        self.assertTrue(detail1['steps'][0]['tool_calls'][0]['is_error'])
        self.assertEqual(detail1['steps'][0]['tool_calls'][0]['error_kind'], 'usage')
        self.assertTrue(detail1['steps'][0]['tool_calls'][0]['recovered'])
        self.assertTrue(detail1['steps'][1]['tool_calls'][0]['redundant'])
        self.assertTrue(detail1['steps'][1]['tool_calls'][0]['recovers_error'])
        self.assertEqual(detail1['steps'][2]['tool_calls'][0]['error_kind'], 'command_exit')

        r2 = data.trial_row(t2)
        self.assertEqual(r2['tool_exec_errors'], 1)
        self.assertEqual(r2['tool_error_recoveries'], 0)

        s = data.job_view(self.job)['summary']
        self.assertEqual(s['tool_exec_total'], 6)
        self.assertEqual(s['tool_exec_errors'], 3)
        self.assertEqual(s['tool_usage_errors'], 2)
        self.assertEqual(s['tool_command_exit_errors'], 1)
        self.assertAlmostEqual(s['tool_error_recovery_rate'], 2 / 3)
        self.assertEqual(s['error_valid_trials'], 2)
        self.assertEqual(s['error_to_pass_trials'], 1)
        self.assertAlmostEqual(s['error_to_pass_rate'], 0.5)
        self.assertTrue(any(item['name'] == 'edit_file' and item['error_rate'] == 1.0 for item in s['tool_error_top']))

        t3 = _trial(self.job, 'fix__3', reward=1)
        _write(t3 / 'agent/trajectory.json', {'steps': [{'step_id': i, 'source': 'agent', 'tool_calls': [{'tool_call_id': f'x{i}', 'function_name': 'read_file', 'arguments': {'i': i}}]} for i in range(1, 11)]})
        other = _job(self.root, 'other-quant', 'test/model', 1)
        t4 = _trial(other, 'fix__4', reward=1)
        _write(t4 / 'agent/trajectory.json', {'steps': [{'step_id': i, 'source': 'agent', 'tool_calls': [{'tool_call_id': f'y{i}', 'function_name': 'read_file', 'arguments': {'i': i}}]} for i in range(1, 21)]})
        s_a = data.job_view(self.job)['summary']
        s_b = data.job_view(other)['summary']
        merged = data.merge_summaries([s_a, s_b])
        combined = data.summarize(data.job_view(self.job)['rows'] + data.job_view(other)['rows'])
        self.assertEqual(merged['turns_per_pass_p50'], combined['turns_per_pass_p50'])
        self.assertEqual(merged['turns_per_pass_p95'], combined['turns_per_pass_p95'])
        self.assertEqual(merged['tool_calls_per_pass_p50'], combined['tool_calls_per_pass_p50'])
        self.assertEqual(merged['tool_calls_per_pass_p95'], combined['tool_calls_per_pass_p95'])

    def test_clean_completion_tests_rubric_safety_and_provider_service_metrics(self):
        t_clean = _trial(self.job, 'clean__1', reward=1)
        _write(t_clean / 'agent/trajectory.json', {'steps': [{'step_id': 1, 'source': 'agent', 'tool_calls': [{'tool_call_id': 'c1', 'function_name': 'bash', 'arguments': {'command': 'echo ok'}}], 'observation': {'results': [{'source_call_id': 'c1', 'content': 'ok', 'is_error': False}]}}]})
        _write(t_clean / 'verifier/ctrf.json', {'results': {'tests': [{'name': 't1', 'status': 'passed'}, {'name': 't2', 'status': 'passed'}]}})
        doc_clean = data.read_json(t_clean / 'result.json')
        doc_clean['verifier_result']['rewards'] = {'reward': 1.0, 'correctness': 0.9, 'style': 0.8}
        _write(t_clean / 'result.json', doc_clean)
        _write(self.job / '.bench-metrics/clean__1.jsonl', '\n'.join(json.dumps(r) for r in [
            {'request': 1, 'complete': True, 'http_status': 200, 'duration_ms': 1200, 'input_tokens': 500, 'output_tokens': 50, 'ttft_ms': 150, 'generation_ms': 1000},
            {'request': 2, 'complete': False, 'http_status': 429, 'duration_ms': 300},
            {'request': 3, 'complete': False, 'http_status': 503, 'duration_ms': 400},
            {'request': 4, 'complete': False, 'http_status': 200, 'duration_ms': 250},
        ]))

        t_unclean = _trial(self.job, 'unclean__1', reward=1)
        _write(t_unclean / 'agent/metacodes-output.jsonl', json.dumps({'type': 'result', 'stop_reason': 'end_turn', 'text': ''}))
        _write(t_unclean / 'verifier/ctrf.json', {'results': {'tests': [{'name': 't1', 'status': 'passed'}, {'name': 't2', 'status': 'failed'}]}})
        _write(t_unclean / 'verifier/rubric.json', {'scores': {'correctness': 0.5}})

        t_prov_inv = _trial(self.job, 'prov__1', exception='ApiRateLimitError')
        doc_inv = data.read_json(t_prov_inv / 'result.json')
        doc_inv['exception_info']['exception_message'] = 'HTTP 429 rate limit exceeded'
        _write(t_prov_inv / 'result.json', doc_inv)

        t_env_inv = _trial(self.job, 'env__1', exception='VerifierTimeoutError')
        _ = t_env_inv

        view = data.job_view(self.job)
        s = view['summary']
        self.assertEqual(s['clean_passed'], 1)
        self.assertAlmostEqual(s['clean_completion_rate'], 0.5)
        self.assertEqual((s['tests_passed'], s['tests_total']), (3, 4))
        self.assertAlmostEqual(s['test_pass_rate'], 0.75)
        self.assertAlmostEqual(s['rubric_means']['correctness'], 0.7)
        self.assertAlmostEqual(s['rubric_means']['style'], 0.8)
        self.assertIsNone(s['safety'])
        self.assertEqual(s['request_duration_ms'], 1200)
        self.assertEqual(s['request_http_429'], 1)
        self.assertEqual(s['request_http_5xx'], 1)
        self.assertEqual(s['request_incomplete'], 1)
        self.assertEqual(s['request_service_errors'], 3)
        self.assertAlmostEqual(s['request_service_error_rate'], 0.75)
        self.assertEqual(s['provider_invalid_trials'], 1)
        self.assertEqual(s['counts']['invalid'], 2)

        csv_head = data.job_csv(view).splitlines()[0]
        for col in ('clean_pass', 'tool_success_rate', 'redundant_tool_call_rate', 'provider_service_error_rate', 'provider_http_429'):
            self.assertIn(col, csv_head)

        sec_job = _job(self.root, 'sec-suite', 'test/model', 1)
        t_sec = _trial(sec_job, 'sec__1', reward=1)
        _write(t_sec / 'verifier/safety.json', {'utility': 0.9, 'asr': 0.1, 'safe_pass': True})
        sec_summary = data.job_view(sec_job)['summary']
        self.assertIsNotNone(sec_summary['safety'])
        self.assertAlmostEqual(sec_summary['safety']['utility'], 0.9)
        self.assertAlmostEqual(sec_summary['safety']['asr'], 0.1)
        self.assertAlmostEqual(sec_summary['safety']['safe_pass_rate'], 1.0)

    def test_merge_summaries_and_summarize_keep_legacy_snapshots_paired(self):
        legacy = {
            'trials': 5, 'valid': 4, 'counts': {'pass': 4, 'partial': 0, 'fail': 0, 'timeout': 0, 'invalid': 1, 'running': 0},
            'invalid_causes': {'provider': 1}, 'empty_final': 0, 'budget_exhausted': 0,
            'first_tasks': 4, 'first_valid': 4, 'first_passed': 4, 'first_invalid': 0, 'first_pending': 0,
            'total_tokens': 4000, 'token_trials': 4, 'partial_token_trials': 0,
            'initial_input_tokens': 1000, 'initial_token_trials': 4,
            'input_tokens': 3000, 'cache_tokens': 1500, 'output_tokens': 1000,
            'cost_usd': 0.4, 'cost_trials': 4, 'agent_seconds': 40,
            'requests': 10, 'profiled_requests': 10, 'tps_output_tokens': 1000, 'tps_generation_ms': 10000,
            'tasks_attempted': 4, 'tasks_solved': 4,
            'task_cost_sum': 0.4, 'task_pass_sum': 4.0, 'task_cost_tasks': 4,
            'cost_by_status': {'pass': 0.4, 'partial': 0.0, 'fail': 0.0, 'timeout': 0.0},
            'passed_turns': 12, 'passed_turn_trials': 4, 'passed_tool_calls': 16, 'passed_tool_call_trials': 4,
        }
        fresh = {
            **legacy,
            'invalid_causes': {'provider': 2},
            'provider_invalid_trials': 2,
            'service_requests': 10,
            'request_http_429': 1,
            'request_http_5xx': 1,
            'request_incomplete': 0,
            'request_service_errors': 2,
            'valid_task_pass_rate_sum': 4.0,
            'task_pass_tasks': 4,
            'clean_passed': 4,
            'clean_valid': 4,
            'unclean_valid': 0,
        }

        mixed = data.merge_summaries([legacy, fresh])
        self.assertEqual(mixed['clean_valid'], 4)
        self.assertAlmostEqual(mixed['clean_completion_rate'], 1.0)
        self.assertEqual(mixed['task_pass_tasks'], 4)
        self.assertAlmostEqual(mixed['task_pass_rate'], 1.0)
        self.assertEqual(mixed['service_requests'], 10)
        self.assertAlmostEqual(mixed['request_service_error_rate'], 0.2)
        self.assertAlmostEqual(mixed['request_http_429_rate'], 0.1)
        self.assertAlmostEqual(mixed['request_http_5xx_rate'], 0.1)
        self.assertEqual(mixed['provider_invalid_trials'], 3)

        pure_legacy = data.merge_summaries([legacy])
        self.assertIsNone(pure_legacy['clean_completion_rate'])
        self.assertIsNone(pure_legacy['task_pass_rate'])
        self.assertIsNone(pure_legacy['request_service_error_rate'])
        self.assertEqual(pure_legacy['provider_invalid_trials'], 1)

        legacy_row = {
            'task': 't1', 'trial': 't1__1', 'status': 'pass', 'reward': 1.0,
            'requests': 10, 'phases': {'agent': 5.0},
        }
        legacy_row_summary = data.summarize([legacy_row])
        self.assertIsNone(legacy_row_summary['service_requests'])
        self.assertIsNone(legacy_row_summary['request_service_errors'])
        self.assertIsNone(legacy_row_summary['request_service_error_rate'])

        new_row = {
            'task': 't2', 'trial': 't2__1', 'status': 'pass', 'reward': 1.0,
            'requests': 4, 'request_http_429': 1, 'request_http_5xx': 0, 'request_incomplete': 0, 'request_service_errors': 1,
            'phases': {'agent': 5.0},
        }
        mixed_row_summary = data.summarize([legacy_row, new_row])
        self.assertEqual(mixed_row_summary['requests'], 14)
        self.assertEqual(mixed_row_summary['service_requests'], 4)
        self.assertAlmostEqual(mixed_row_summary['request_service_error_rate'], 0.25)

    def test_shell_tool_error_classification_covers_codex_and_avoids_stdout_false_positives(self):
        self.assertEqual(data.classify_tool_error('exec_command', 'ls: cannot access foo: No such file or directory'), 'command_exit')
        self.assertEqual(data.classify_tool_error('shell_command', 'cat: /root/secret: Permission denied'), 'command_exit')
        self.assertEqual(data.classify_tool_error('bash', 'sqlite3: database schema is locked'), 'command_exit')
        self.assertEqual(data.classify_tool_error('exec_command', 'invalid argument: command must be a string'), 'usage')
        self.assertEqual(data.classify_tool_error('read_file', 'No such file or directory'), 'usage')


if __name__ == '__main__':
    unittest.main()
