#!/usr/bin/ucode
/*
 * SPDX-License-Identifier: GPL-2.0-only
 *
 * Copyright (C) 2023 ImmortalWrt.org
 */

'use strict';

import { md5 } from 'digest';
import { mkdtemp, open, readfile, rmdir, unlink } from 'fs';
import { connect } from 'ubus';
import { cursor } from 'uci';

import {
	decodeBase64Str, getTime, isBinary, isEmpty, normalizeList, shellQuote, usable_dns_server,
	reconcileUrltestNodes, reserveUniqueLabel, synchronizeNodeLabels, RUN_DIR
} from 'homeproxy';
import { realityFingerprint } from 'protocol';
import { decodeSubscription, parseSubscriptionNode } from 'subscription_parser';

/* UCI config start */
const uci = cursor();

const uciconfig = 'homeproxy';
uci.load(uciconfig);

const uciinfra = 'infra',
      ucinode = 'node',
      ucisubscription = 'subscription',
      ucidnsoverride = 'dns_override';

const allow_insecure = uci.get(uciconfig, ucisubscription, 'allow_insecure') || '0',
      fetch_provider_dns = uci.get(uciconfig, ucisubscription, 'fetch_provider_dns') || '1',
      filter_mode = uci.get(uciconfig, ucisubscription, 'filter_nodes') || 'disabled',
      filter_keywords = normalizeList(uci.get(uciconfig, ucisubscription, 'filter_keywords')),
      packet_encoding = uci.get(uciconfig, ucisubscription, 'packet_encoding') || 'xudp',
      subscription_urls = normalizeList(uci.get(uciconfig, ucisubscription, 'subscription_url')),
      user_agent = uci.get(uciconfig, ucisubscription, 'user_agent'),
      via_proxy = uci.get(uciconfig, ucisubscription, 'update_via_proxy') || '0';
const mixed_port = int(uci.get(uciconfig, uciinfra, 'mixed_port')) || 5330;
const update_proxy = (via_proxy === '1') ? `http://127.0.0.1:${mixed_port}` : null;
const service_running = system('/etc/init.d/homeproxy running >/dev/null 2>&1') === 0;

/* UCI config end */

/* Common var start */
const node_cache = {},
      node_result = [],
      reconcile_group = {};

const ubus = connect();
const sing_features = ubus.call('luci.homeproxy', 'singbox_get_features', {}) || {};
/* Common var end */

/* Log */
system(`mkdir -p ${RUN_DIR}`);
const node_log = open(RUN_DIR + '/subscription-nodes.log', 'w', 0600);
const node_log_limit = 256 * 1024;
let node_log_size = 0, node_log_truncated = false;

function log_node_detail(line) {
	if (!node_log || node_log_truncated)
		return;
	line = replace(line, /[[:cntrl:]]/g, ' ') + '\n';
	try {
		if (node_log_size + length(line) > node_log_limit - 50) {
			node_log.write('Node information truncated at 256 KiB.\n');
			node_log_truncated = true;
			return;
		}
		if (node_log.write(line) !== length(line))
			node_log_truncated = true;
		node_log_size += length(line);
	} catch (e) {
		node_log_truncated = true;
	}
}

function subscription_origin(url) {
	const parts = match(url, /^(https?):\/\/([^\/?#[:space:]@]*@)?(\[[0-9a-f:.]+\]|[a-z0-9._-]+)(:[0-9]{1,5})?([\/?#]|$)/i);
	return parts ? lc(parts[1]) + '://' + parts[3] + (parts[4] || '') + '/' : '(unknown origin)';
}

function describe_node(node) {
	const label = substr(node.label || '(unnamed node)', 0, 160);
	const address = index(node.address || '', ':') >= 0 ? '[' + node.address + ']' : node.address;
	return label + (address ? sprintf(' [%s %s:%s]', node.type, address, node.port) : '');
}

function log(...args) {
	const logfile = open(`${RUN_DIR}/homeproxy.log`, 'a');
	if (!logfile)
		return;

	try {
		logfile.write(`${getTime()} [SUBSCRIBE] ${join(' ', args)}\n`);
	} catch (e) {
		/* Logging must not abort subscription processing. */
	}
	logfile.close();
}

function log_error(prefix, error) {
	const error_type = error?.type || 'Error';
	const error_message = replace(error?.message || 'unknown error', /[[:cntrl:]]/g, ' ');

	log(sprintf('%s: %s: %s', prefix, error_type, substr(error_message, 0, 160)));
}

let node_rejections = {}, node_rejection;
function reject_node(reason) {
	node_rejections[reason] = (node_rejections[reason] || 0) + 1;
	node_rejection = reason;
	return null;
}

function compileFilters() {
	let patterns = [], seen = {};
	if (filter_mode !== 'disabled') {
		for (let keyword in filter_keywords) {
			if (seen[keyword])
				continue;
			seen[keyword] = true;
			try {
				push(patterns, regexp(keyword));
			} catch (e) {
				log('Ignoring an invalid subscription filter expression.');
			}
		}
	}
	return patterns;
}

const filters = compileFilters();

function filter_check(name) {
	if (isEmpty(name) || filter_mode === 'disabled' || !length(filter_keywords))
		return false;

	for (let pattern in filters)
		if (match(name, pattern))
			return filter_mode !== 'whitelist';
	return filter_mode === 'whitelist';
}

function values_equal(left, right) {
	if (left in [null, '', 'nil'] && right in [null, '', 'nil'])
		return true;
	return sprintf('%J', left) === sprintf('%J', right);
}

function fetchSubscription(url, ua, proxyUrl) {
	if (!url || type(url) !== 'string')
		return { error: 'invalid URL' };

	if (!ua)
		ua = 'homeproxy';

	const maxSize = 4 * 1024 * 1024;
	const proxyArg = proxyUrl ? `--proxy ${shellQuote(proxyUrl)} ` : '';
	const dir = mkdtemp(RUN_DIR + '/subscription.XXXXXX');
	if (!dir)
		return { error: 'failed to prepare download directory' };
	const path = dir + '/download';
	const exitcode = system(
		`/usr/bin/curl -fsSL --compressed --retry 3 --retry-all-errors --retry-delay 1 ` +
		`--connect-timeout 10 --max-time 60 --max-filesize ${maxSize} ` +
		`${proxyArg}-A ${shellQuote(ua)} -o ${shellQuote(path)} -- ${shellQuote(url)} 2>/dev/null`
	);
	const output = exitcode === 0 ? readfile(path, maxSize + 1) : null;
	unlink(path);
	rmdir(dir);
	if (exitcode === 63 || length(output) > maxSize)
		return { error: 'response exceeds 4 MiB' };
	if (exitcode !== 0)
		return { error: sprintf('curl exit %d', exitcode) };
	if (output === null)
		return { error: 'failed to read response' };
	if (isBinary(output))
		return { error: 'response is not text' };
	const content = trim(output);
	return content ? { content } : { error: 'empty response' };
};

/* Provider DNS parsing start */
/* V2Board-style panels negotiate the subscription format through the
   User-Agent or an explicit flag parameter, and a flag wins over the UA.
   The default "homeproxy" UA yields a bare node list without any dns
   section. `flag=meta` is the template Mihomo clients get: its
   proxy-server-nameserver is the resolver the airport runs for its own node
   domains, often a private DoH. The `flag=clash` template serves the
   original Clash client and tends to list public resolvers only, so it is
   the fallback. A flag already in the URL came from the panel: keep it. */
function provider_dns_url(url, flag) {
	if (isEmpty(url) || !match(url, /[?&]token=/))
		return url;
	if (match(url, /[?&]flag=/))
		return url;
	return url + (match(url, /\?/) ? '&' : '?') + 'flag=' + flag;
}

/* Panels that only look at the User-Agent get one matching the flag. */
function provider_dns_user_agent(flag) {
	return (flag === 'meta') ? 'clash.meta' : 'clash';
}

function strip_yaml_comment(value) {
	let quote = null, i = 0;
	while (i < length(value)) {
		const c = substr(value, i, 1);
		if (quote) {
			if (c === quote)
				quote = null;
		} else if (c === '"' || c === "'") {
			quote = c;
		} else if (c === '#' && (i === 0 || match(substr(value, i - 1, 1), /\s/))) {
			return rtrim(substr(value, 0, i));
		}
		i++;
	}
	return rtrim(value);
}

function yaml_scalar(value) {
	value = trim(strip_yaml_comment(trim(value || '')));
	if (match(value, /^".*"$/) || match(value, /^'.*'$/))
		value = substr(value, 1, length(value) - 2);
	return trim(value);
}

/* Split a YAML flow sequence on top-level commas only. */
function split_yaml_list(value) {
	let result = [], current = '', quote = null, depth = 0;
	for (let i = 0; i < length(value); i++) {
		const c = substr(value, i, 1);
		if (quote) {
			current += c;
			if (c === quote)
				quote = null;
		} else if (c === '"' || c === "'") {
			quote = c;
			current += c;
		} else if (c === '[' || c === '{') {
			depth++;
			current += c;
		} else if (c === ']' || c === '}') {
			if (depth > 0)
				depth--;
			current += c;
		} else if (c === ',' && depth === 0) {
			push(result, current);
			current = '';
		} else {
			current += c;
		}
	}
	push(result, current);
	return result;
}

function yaml_list(value) {
	value = trim(strip_yaml_comment(trim(value || '')));
	if (match(value, /^\[.*\]$/))
		value = substr(value, 1, length(value) - 2);

	let result = [];
	for (let item in split_yaml_list(value)) {
		item = yaml_scalar(item);
		if (!isEmpty(item))
			push(result, item);
	}
	return result;
}

/* Node YAML is decoded by `sing-box tools yaml-proxies` in decodeSubscription,
   so no flow-mapping parser is needed here; the helpers above only serve the
   dns section of the subscription response. */

const provider_dns_keys = ['proxy-server-nameserver', 'nameserver', 'default-nameserver'];

function collect_provider_dns(servers, section, value) {
	const item = yaml_scalar(value);
	if (isEmpty(item))
		return;
	/* A '#' suffix asks mihomo to send the query through a named proxy group.
	   We cannot map that to a sing-box detour, so reject it loudly instead of
	   silently turning a proxied resolver into a direct one. */
	if (match(item, /#/)) {
		log(sprintf('Ignoring provider DNS with proxy suffix: %s.', item));
		return;
	}
	if (!usable_dns_server(item)) {
		if (!(item in ['system', 'fake-ip', 'localhost', 'local', 'any']))
			log(sprintf('Ignoring unsupported provider DNS server: %s.', item));
		return;
	}

	if (section === 'proxy-server-nameserver')
		push(servers.proxy, item);
	else if (section === 'nameserver')
		push(servers.nameserver, item);
	else if (section === 'default-nameserver')
		push(servers.bootstrap, item);
}

/* Whole-section flow style: dns: {nameserver: [...], ...} */
function collect_provider_dns_flow(servers, value) {
	value = trim(strip_yaml_comment(value));
	if (!match(value, /^\{.*\}$/))
		return;

	value = substr(value, 1, length(value) - 2);
	for (let pair in split_yaml_list(value)) {
		const m = match(trim(pair), /^([A-Za-z0-9_-]+)\s*:\s*(.*)$/);
		if (!m || !(m[1] in provider_dns_keys))
			continue;
		for (let item in yaml_list(m[2]))
			collect_provider_dns(servers, m[1], item);
	}
}

function unique_values(values) {
	let seen = {}, result = [];
	for (let value in values) {
		if (value in seen)
			continue;
		seen[value] = true;
		push(result, value);
	}
	return result;
}

/* Manual DNS overrides keyed by subscription URL hash. Each override is a
   standalone section so several subscriptions can carry different resolvers. */
function load_manual_dns_overrides() {
	const overrides = {};
	uci.foreach(uciconfig, ucidnsoverride, (section) => {
		const hash = uci.get(uciconfig, section['.name'], 'subscription_hash');
		if (isEmpty(hash))
			return null;
		/* `list server` is the documented form; a single option still works. */
		const servers = normalizeList(uci.get(uciconfig, section['.name'], 'server'));
		const bootstrap = normalizeList(uci.get(uciconfig, section['.name'], 'bootstrap'));
		const proxy = [], boot = [];
		for (let value in servers) {
			value = trim(value);
			if (!isEmpty(value) && usable_dns_server(value))
				push(proxy, value);
		}
		for (let value in bootstrap) {
			value = trim(value);
			if (!isEmpty(value) && usable_dns_server(value))
				push(boot, value);
		}
		overrides[hash] = {
			proxy: unique_values(proxy),
			nameserver: [],
			bootstrap: unique_values(boot)
		};
	});
	return overrides;
}

const manual_dns_overrides = load_manual_dns_overrides();

function parse_provider_dns(text) {
	if (isEmpty(text) || type(text) !== 'string')
		return null;

	let in_dns = false, child_indent = -1, list_indent = -1, section = null;
	let servers = { proxy: [], nameserver: [], bootstrap: [] };

	for (let raw in split(text, '\n')) {
		raw = rtrim(raw);
		const line = trim(raw);
		if (isEmpty(line) || substr(line, 0, 1) === '#')
			continue;

		let indent = 0;
		while (indent < length(raw)) {
			const c = substr(raw, indent, 1);
			if (c === ' ')
				indent++;
			else if (c === '\t')
				indent += 8;
			else
				break;
		}

		/* Only a top-level dns: key opens the section. A later duplicate
		   replaces an earlier one, matching YAML's last-key-wins semantics. */
		if (indent === 0) {
			const dm = match(line, /^[^A-Za-z0-9_-]*dns\s*:\s*(.*)$/);
			if (dm) {
				in_dns = true;
				child_indent = -1;
				list_indent = -1;
				section = null;
				servers = { proxy: [], nameserver: [], bootstrap: [] };

				const inline = trim(strip_yaml_comment(dm[1]));
				if (!isEmpty(inline)) {
					collect_provider_dns_flow(servers, inline);
					in_dns = false;
				}
				continue;
			}

			in_dns = false;
			section = null;
			list_indent = -1;
			continue;
		}

		if (!in_dns)
			continue;
		if (child_indent < 0)
			child_indent = indent;

		/* YAML allows list items indented under the key or aligned with it. */
		const lm = match(line, /^-\s+(.*)$/);
		if (lm) {
			if (section && (indent > child_indent || indent === list_indent))
				collect_provider_dns(servers, section, lm[1]);
			continue;
		}

		if (indent !== child_indent)
			continue;

		const m = match(line, /^([A-Za-z0-9_-]+):\s*(.*)$/);
		section = null;
		list_indent = -1;
		if (!m || !(m[1] in provider_dns_keys))
			continue;

		section = m[1];
		/* Strip the comment before deciding whether the key has an inline
		   value; otherwise "proxy-server-nameserver: # note" swallows the
		   whole block sequence that follows it. */
		const inline = trim(strip_yaml_comment(m[2]));
		if (!isEmpty(inline)) {
			for (let item in yaml_list(inline))
				collect_provider_dns(servers, section, item);
			section = null;
		} else {
			list_indent = child_indent;
		}
	}

	servers.proxy = unique_values(servers.proxy);
	servers.nameserver = unique_values(servers.nameserver);
	servers.bootstrap = unique_values(servers.bootstrap);

	if (!length(servers.proxy) && !length(servers.nameserver))
		return null;
	return servers;
}

function parse_provider_dns_response(text) {
	let server = parse_provider_dns(text);
	/* Only a base64 payload can hide a dns section from the plain scan, so
	   spare the decode for YAML, JSON and share-link lists. */
	if (isEmpty(server) && type(text) === 'string' &&
	    match(text, /^[A-Za-z0-9+\/=_\-\s]+$/)) {
		const decoded = decodeBase64Str(text);
		if (!isEmpty(decoded))
			server = parse_provider_dns(decoded);
	}
	return server;
}

/* True when the payload already is a Clash/Mihomo configuration. It then
   came from an identity the user chose, so it is taken as is and no other
   variant is requested for its dns section. */
function is_clash_config(text) {
	if (isEmpty(text) || type(text) !== 'string')
		return false;

	/* A top-level `proxies:` key; indented lines are never top-level. */
	for (let raw in split(text, '\n')) {
		raw = rtrim(raw);
		if (isEmpty(raw) || substr(raw, 0, 1) === '#' || substr(raw, 0, 1) === ' ')
			continue;
		if (match(raw, /^proxies\s*:/))
			return true;
	}
	return false;
}

/* The Mihomo template first; the Clash one only when it carries no usable
   DNS. A URL that takes no flag has nothing to ask for a second time. */
function request_provider_dns(url, source) {
	for (let flag in ['meta', 'clash']) {
		const dns_url = provider_dns_url(url, flag);
		if (dns_url === url)
			return null;
		const response = fetchSubscription(dns_url, provider_dns_user_agent(flag), update_proxy);
		if (response.error)
			log(sprintf('Subscription %s: %s template request failed (%s).', source, flag, response.error));
		else if (!isEmpty(response.content)) {
			const provider_dns = parse_provider_dns_response(response.content);
			if (!isEmpty(provider_dns))
				return provider_dns;
		}
	}
	return null;
}

/* Prefer encrypted transports for node domains: DoH > DoH3 > DoT > QUIC >
   plain TCP/UDP > a bare IP (plain UDP:53). */
function provider_dns_rank(server) {
	server = lc(server);
	if (match(server, /^https:\/\//))
		return 0;
	if (match(server, /^h3:\/\//))
		return 1;
	if (match(server, /^tls:\/\//))
		return 2;
	if (match(server, /^quic:\/\//))
		return 3;
	if (match(server, /^(tcp|udp):\/\//))
		return 4;
	return 5;
}

function select_provider_dns(list) {
	let best = null, best_rank = 99;
	for (let item in list) {
		const rank = provider_dns_rank(item);
		if (rank < best_rank) {
			best = item;
			best_rank = rank;
		}
	}
	return best;
}

/* A bootstrap resolver should itself be a literal IP when possible. */
function select_provider_bootstrap(list) {
	let best = null, best_rank = 99;
	for (let item in list) {
		const lower = lc(item);
		let rank = 5;
		if (!match(lower, /^[a-z][a-z0-9+.-]*:\/\//))
			rank = 0;
		else if (match(lower, /^tls:\/\//))
			rank = 1;
		else if (match(lower, /^(https|h3):\/\//))
			rank = 2;

		if (rank < best_rank) {
			best = item;
			best_rank = rank;
		}
	}
	return best;
}

/* Cheap literal check: avoids forking /sbin/validate_data twice per node.
   An IPv6 literal always contains a colon; without that requirement a
   single-label host made of hex characters only (e.g. "cafe") would pass. */
function is_ip_address(value) {
	return match(value, /^(\d{1,3}\.){3}\d{1,3}$/) != null ||
		(index(value, ':') >= 0 && match(value, /^[0-9A-Fa-f:]+$/) != null);
}

function apply_provider_dns(config, provider_dns) {
	if (isEmpty(provider_dns) || isEmpty(config.address))
		return;
	if (is_ip_address(config.address))
		return;

	/* mihomo uses proxy-server-nameserver as the resolver set for node
	   domains; nameserver is only the fallback when the former is absent. */
	const dns_list = length(provider_dns.proxy) ? provider_dns.proxy : provider_dns.nameserver;
	const server = select_provider_dns(dns_list);
	if (isEmpty(server))
		return;

	/* Subscription-owned fields: the node editor owns node_dns_server. */
	config.provider_dns_server = server;

	const bootstrap = select_provider_bootstrap(provider_dns.bootstrap);
	if (!isEmpty(bootstrap) && bootstrap !== server)
		config.provider_dns_bootstrap = bootstrap;
}
/* Provider DNS parsing end */

function collectSubscriptions() {
	const seen_urls = {};
	for (let configured_url in subscription_urls) {
		const url = replace(configured_url, /#.*$/, '');
		const source = subscription_origin(url);
		if (seen_urls[url]) {
			log(sprintf('Skipping duplicate subscription %s.', source));
			continue;
		}
		seen_urls[url] = true;
		const groupHash = md5(url);
		node_cache[groupHash] = {};
		const seen_configs = {};
		reconcile_group[groupHash] = false;
		log_node_detail(sprintf('%s Subscription %s', getTime(), source));

		try {
			const response = fetchSubscription(url, user_agent, update_proxy);
			if (response.error) {
				const reason = sprintf('Download failed (%s). Existing nodes preserved.', response.error);
				log(sprintf('Subscription %s: %s', source, reason));
				log_node_detail('  ' + reason);
				continue;
			}

			/* A manual override wins over anything the subscription reports.
			   Otherwise provider DNS normally comes from the same response as
			   the nodes. Panels using UA-based format negotiation only include
			   the dns section in their Clash YAML variants, so request those
			   when the primary response carries no DNS: the Mihomo template
			   first, the Clash one as the fallback. A response that already
			   is a Clash config reflects a UA the user chose; it is taken as
			   is. */
			let provider_dns = null;
			if (fetch_provider_dns === '1') {
				if (groupHash in manual_dns_overrides) {
					provider_dns = manual_dns_overrides[groupHash];
					log(sprintf('Subscription %s: using the manual DNS override.', source));
				} else {
					provider_dns = parse_provider_dns_response(response.content);
					if (isEmpty(provider_dns) && !is_clash_config(response.content))
						provider_dns = request_provider_dns(url, source);
				}
			}

			const nodes = decodeSubscription(response.content, true);

			let count = 0, invalid = 0, filtered = 0, duplicate = 0;
			node_rejections = {};
			const label_occurrences = {};
			let position = 0;
			for (let node in nodes) {
				position++;
				node_rejection = null;
				try {
					let config;
					if (!isEmpty(node))
						config = parseSubscriptionNode(node, sing_features, reject_node);
					if (isEmpty(config)) {
						invalid++;
						const label = type(node) === 'object' && (node.name || node.remarks);
						log_node_detail(sprintf('  Invalid entry #%d%s: %s.', position,
							label ? ' (' + substr(sprintf('%s', label), 0, 160) + ')' : '',
							node_rejection || 'unsupported or invalid node'));
						continue;
					}
					config.tls_utls = realityFingerprint(config, sing_features.with_utls);

					const label = config.label;
					config.label = null;
					apply_provider_dns(config, provider_dns);
					const confHash = md5(sprintf('%J', config));
					config.label = label;

					if (filter_check(config.label)) {
						filtered++;
						log_node_detail('  Filtered: ' + describe_node(config));
					} else if (seen_configs[confHash]) {
						duplicate++;
						log_node_detail('  Duplicate: ' + describe_node(config));
					} else {
						const occurrence = (label_occurrences[label] || 0) + 1;
						label_occurrences[label] = occurrence;
						const nameHash = md5(groupHash + ':' + label +
							(occurrence > 1 ? ':' + occurrence : ''));

						if (node_cache[groupHash][nameHash]) {
							duplicate++;
							log_node_detail('  Duplicate: ' + describe_node(config));
							continue;
						}

						/* An explicit value from the subscription wins; the
						   global switch is only a fallback for sources that do
						   not express a preference. Non-TLS nodes are always
						   stored as '0' so a stale '1' cannot survive. */
						if (config.tls !== '1') {
							config.tls_insecure = '0';
						} else if (config.tls_insecure !== '1' && config.tls_insecure !== '0') {
							config.tls_insecure = (allow_insecure === '1') ? '1' : '0';
						}
						if (config.type in ['vless', 'vmess'] && isEmpty(config.packet_encoding))
							config.packet_encoding = packet_encoding;

						config.grouphash = groupHash;
						config.__section_id = nameHash;
						push(node_result, config);
						seen_configs[confHash] = true;
						node_cache[groupHash][nameHash] = config;

						count++;
						log_node_detail('  Accepted: ' + describe_node(config));
					}
				} catch (e) {
					invalid++;
					reject_node('node parsing error');
					log_node_detail(sprintf('  Invalid entry #%d: node parsing error.', position));
				}
			}
			reconcile_group[groupHash] = invalid === 0;

			const reasons = map(keys(node_rejections), (reason) => sprintf('%s: %d', reason, node_rejections[reason]));
			const summary = sprintf('%d/%d accepted, %d invalid, %d filtered, %d duplicate.%s%s',
				count, length(nodes), invalid, filtered, duplicate,
				length(reasons) ? ' Reasons: ' + join(', ', reasons) + '.' : '',
				!count || invalid ? ' Preserving unmatched nodes.' : '');
			log(sprintf('Subscription %s: %s', source, summary));
			log_node_detail('  ' + summary);
			log_node_detail('');
		} catch (e) {
			log_error(sprintf('Failed to process subscription %s', source), e);
			log_node_detail('  Failed to process subscription. Existing unmatched nodes preserved.');
		}
	}

}


function main() {
	collectSubscriptions();
	if (isEmpty(node_result)) {
		log('No usable subscription nodes found. Existing configuration preserved.');
		log_node_detail('No usable subscription nodes found. Existing configuration preserved.');
		return false;
	}

	const incoming_sections = {};
	for (let node in node_result)
		incoming_sections[node.__section_id] = true;
	const label_state = synchronizeNodeLabels(uci, uciconfig, (cfg) => {
		const cached_group = cfg.grouphash ? node_cache[cfg.grouphash] : null;
		const preserving_node = !cfg.grouphash || (cached_group &&
			(length(cached_group) === 0 || reconcile_group[cfg.grouphash] !== true));
		const incoming_subscription_node = cfg.grouphash && incoming_sections[cfg['.name']];
		return preserving_node && !incoming_subscription_node;
	});
	for (let node in node_result)
		node.label = reserveUniqueLabel(label_state.used, node.label, node.__section_id);

	let added = 0, removed = 0, updated = label_state.changed, save_failed = 0;
	log_node_detail('Changes to saved nodes:');
	uci.foreach(uciconfig, ucinode, (cfg) => {
		/* Nodes created by the user */
		if (!cfg.grouphash)
			return null;

		/* Subscription URL was removed from the configuration. */
		if (!(cfg.grouphash in node_cache)) {
			uci.delete(uciconfig, cfg['.name']);
			removed++;
			log_node_detail('  Removed (subscription deleted): ' + describe_node(cfg));
			return null;
		}

		/* Empty object - failed to fetch nodes */
		const cached_group = node_cache[cfg.grouphash];
		if (!cached_group || length(cached_group) === 0)
			return null;

		if (!cached_group[cfg['.name']]) {
			if (reconcile_group[cfg.grouphash] !== true)
				return null;
			uci.delete(uciconfig, cfg['.name']);
			removed++;
			log_node_detail('  Removed: ' + describe_node(cfg));
		} else {
			const next = cached_group[cfg['.name']];
			let changed = false;
			/* node_dns_server is owned by the node editor, never by a subscription. */
			const preserve_options = ['node_dns_server'];
			for (let option in keys(cfg))
				if (!match(option, /^\./) && !(option in next) &&
				    !(option in preserve_options)) {
					uci.delete(uciconfig, cfg['.name'], option);
					changed = true;
				}

			for (let option in keys(next))
				if (!match(option, /^__/) && option !== 'isExisting' && !values_equal(cfg[option], next[option])) {
					uci.set(uciconfig, cfg['.name'], option, next[option]);
					changed = true;
				}

			next.isExisting = true;
			if (changed) {
				updated++;
				log_node_detail('  Updated: ' + describe_node(next));
			}
		}
	});

	map(node_result, (node) => {
		if (node.isExisting)
			return null;

		const nameHash = node.__section_id;
		try {
			uci.set(uciconfig, nameHash, 'node');
			map(keys(node), (v) => {
				if (!match(v, /^__/))
					uci.set(uciconfig, nameHash, v, node[v]);
			});

			added++;
			log_node_detail('  Added: ' + describe_node(node));
		} catch (e) {
			uci.delete(uciconfig, nameHash);
			save_failed++;
			log_node_detail('  Write failed: ' + describe_node(node));
		}
	});

	reconcileUrltestNodes(uci, uciconfig, (message) => log(message));

	const config_changed = !isEmpty(uci.changes(uciconfig));
	if (save_failed) {
		log('Failed to stage all subscription nodes. Existing configuration preserved.');
		return false;
	}
	if (!config_changed) {
		log(sprintf('Subscription configuration is unchanged (%d node writes failed).', save_failed));
		log_node_detail('  No changes saved.');
		return;
	}
	if (uci.commit(uciconfig) !== true) {
		log('Failed to save subscription changes to UCI.');
		log_node_detail('  Failed to save changes.');
		return false;
	}
	log(sprintf('Saved subscriptions: %d added, %d updated, %d removed, %d node writes failed.',
		added, updated, removed, save_failed));
	log_node_detail(sprintf('Saved: %d added, %d updated, %d removed, %d node writes failed.',
		added, updated, removed, save_failed));
	if (!service_running) {
		log('Saved changes will be applied when HomeProxy starts.');
		log_node_detail('Saved changes will be applied when HomeProxy starts.');
		return;
	}
	if (system('/etc/init.d/homeproxy reload >/dev/null 2>&1') !== 0) {
		log('Saved subscription changes, but the service could not apply them. See the service log.');
		log_node_detail('Saved subscription changes, but the service could not apply them.');
		return false;
	}
	log('Subscription changes applied to HomeProxy.');
	log_node_detail('Subscription changes applied to HomeProxy.');
}

if (isEmpty(subscription_urls)) {
	log('No subscription URLs configured.');
	log_node_detail('No subscription URLs configured.');
	exit(0);
}
log_node_detail(sprintf('%s Subscription update started (%s).', getTime(), getenv('HOMEPROXY_UPDATE_SOURCE') || 'manual'));
let failed;
try {
	failed = main() === false;
} catch (e) {
	log_error('Subscription update failed', e);
	failed = true;
}
log_node_detail(sprintf('%s Subscription update %s.', getTime(), failed ? 'failed' : 'completed'));
node_log?.close();
exit(failed ? 1 : 0);
