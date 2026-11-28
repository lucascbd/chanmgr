'use strict';

let uci = require('uci');
let chan = require('chanmgr.chan');
let score = require('chanmgr.score');
let parse = require('chanmgr.parse');
let ctl = require('chanmgr.controller');

// controller without radios + two APs (2.4 GHz AP + 5 GHz AP/mesh radio)
function phy2g() {
	return map([ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13 ], (c) => ({ channel: c, freq: chan.chan2freq('2g', c) }));
}

function ap(mac2, mac5, ch2, ch5, phy5) {
	return {
		ok: true,
		radios: {
			radio0: { band: '2g', htmode: 'HE20', channel: ch2, width: 20, center: ch2, bssids: [ mac2 ], channels: phy2g(), has_mesh: false },
			radio1: { band: '5g', htmode: 'HE80', channel: ch5, width: 80, center: chan.spec('5g', ch5, 80).center, bssids: [ mac5 ], channels: phy5, has_mesh: true }
		}
	};
}

return function(t) {
	uci.data.chanmgr = {
		main: { '.type': 'chanmgr', enabled: '1', mode: 'apply', eval_times: [ '03:00' ], channels_2g: [ '1', '6', '11' ], min_gain_rel: '30' },
		local: { '.type': 'node', enabled: '0' },
		ap1: { '.type': 'node', host: '10.0.0.2', username: 'chanmgr', password: 'x', lock: 'radio2' },
		ap2: { '.type': 'node', host: '10.0.0.3', exclude: [ 'radio2' ] },
		mesh: { '.type': 'group', member: [ 'ap1/radio1', 'ap2/radio1' ] }
	};

	let cfg = ctl.config();

	t.eq(map(cfg.nodes, (n) => [ n.name, n.type ]), [ [ 'ap1', 'remote' ], [ 'ap2', 'remote' ] ], 'config: disabled local node skipped');
	t.eq([ cfg.mode, cfg.eval_times, cfg.min_gain_rel, cfg.channels_2g ], [ 'apply', [ '03:00' ], 30, [ 1, 6, 11 ] ], 'config: main options');
	t.eq([ cfg.nodes[0].lock, cfg.nodes[1].exclude ], [ [ 'radio2' ], [ 'radio2' ] ], 'config: lists');
	t.eq(cfg.groups, [ { name: 'mesh', members: [ 'ap1/radio1', 'ap2/radio1' ] } ], 'config: groups');

	// sections added in LuCI are anonymous and carry "name"; duplicates are skipped
	uci.data.chanmgr.cfg0a1b2c = { '.type': 'node', name: 'ap3', host: '10.0.0.4' };
	uci.data.chanmgr.cfg0a1b2d = { '.type': 'node', name: 'ap1', host: '10.0.0.9' };
	uci.data.chanmgr.cfg0a1b2e = { '.type': 'group', name: 'g24', member: [ 'ap1/radio0', 'ap3/radio0' ] };

	let cfg2 = ctl.config();

	t.eq(map(cfg2.nodes, (n) => [ n.name, n.host ]), [ [ 'ap1', '10.0.0.2' ], [ 'ap2', '10.0.0.3' ], [ 'ap3', '10.0.0.4' ] ], 'config: anonymous nodes by name, duplicate skipped');
	t.eq(map(cfg2.groups, (g) => g.name), [ 'mesh', 'g24' ], 'config: anonymous group by name');

	delete uci.data.chanmgr.cfg0a1b2c;
	delete uci.data.chanmgr.cfg0a1b2d;
	delete uci.data.chanmgr.cfg0a1b2e;

	let phy5 = parse.phy_channels(t.fixture('phy_5g.txt'));
	let st = {
		nodes: {
			ap1: ap('0a:00:00:00:01:01', '0a:00:00:00:01:02', 1, 36, phy5),
			ap2: ap('0a:00:00:00:02:01', '0a:00:00:00:02:02', 1, 36, phy5)
		},
		util: { 'ap1/radio0': { freq: 2412, value: 0.4 } }
	};

	let scans = {
		'ap1/radio0': {
			neighbors: [
				{ bssid: '0a:00:00:00:02:01', freq: 2412, signal: -55 },        // ap2 (own)
				{ bssid: '0e:00:00:00:02:01', freq: 2412, signal: -56 },        // ap2 secondary BSSID (own)
				{ bssid: '11:11:11:11:11:11', freq: 2437, signal: -60, ssid: 'n1' },
				{ bssid: '22:22:22:22:22:22', freq: 5180, signal: -40 }         // other band: ignored
			],
			survey: [ { freq: 2412, active: 100, busy: 90, tx: 0 }, { freq: 2462, active: 100, busy: 10, tx: 0 } ]
		},
		'ap2/radio0': { neighbors: [ { bssid: '0a:00:00:00:01:01', freq: 2412, signal: -58 } ], survey: [] },
		'ap1/radio1': { neighbors: [ { bssid: '33:33:33:33:33:33', freq: 5180, signal: -60, primary: 36, sec_offset: 'above', vht_width: 1, seg1: 42 } ], survey: [] },
		'ap2/radio1': { neighbors: [], survey: [] }
	};

	let m = ctl.build_model(cfg, st, scans);

	t.eq(sort(keys(m.radios)), [ 'ap1/radio0', 'ap1/radio1', 'ap2/radio0', 'ap2/radio1' ], 'model: radios');
	t.eq(map(m.radios['ap1/radio0'].neighbors, (n) => n.bssid), [ '11:11:11:11:11:11' ], 'model: own + other band filtered');
	t.eq(m.pairs, [ { a: 'ap1/radio0', b: 'ap2/radio0', signal: -55 } ], 'model: own pair, strongest signal');
	t.near(m.radios['ap1/radio0'].util['2412'], 0.4, 'model: sampled util overrides scan survey');
	t.near(m.radios['ap1/radio0'].util['2462'], 0.1, 'model: scan survey util');

	let b5 = m.bands['5g'];

	t.eq(map(b5.units, (u) => [ u.id, u.radios, u.locked ]), [ [ 'group:mesh', [ 'ap1/radio1', 'ap2/radio1' ], null ] ], 'model: mesh group is one unit');

	let plan_band = (band) => {
		let cm = ctl.capacity_model(cfg, st, m, band, time());

		return [ cm.units, score.plan(cm.units, cm.radios, m.pairs, cfg) ];
	};

	let r5 = plan_band('5g'), p = r5[1];
	t.eq(chan.key(p.best['group:mesh']), '149/80', '5g: group leaves congested block');
	t.eq(map(r5[0][0].candidates, (s) => s.width), [ 80, 80 ], '5g: current width only while width analysis is off');

	// width analysis: a group only gets the widths every member's hardware supports
	let cfgw = { ...cfg, width_analysis: true, widths_5g: [ 40, 80, 160 ], dfs: 'all' };
	let widths = () => uniq(sort(map(ctl.capacity_model(cfgw, st, ctl.build_model(cfgw, st, scans), '5g', time()).units[0].candidates, (s) => s.width)));

	t.eq(widths(), [ 40, 80, 160 ], '5g widths: no hardware limit reported');
	st.nodes.ap1.radios.radio1.max_width = 160;
	st.nodes.ap2.radios.radio1.max_width = 80;
	t.eq(widths(), [ 40, 80 ], '5g widths: group limited by its narrowest radio');
	delete st.nodes.ap1.radios.radio1.max_width;
	delete st.nodes.ap2.radios.radio1.max_width;

	// DFS only outside mesh groups: the group gets no 160 MHz block (all include DFS)
	cfgw.dfs = 'nomesh';
	t.eq(widths(), [ 40, 80 ], 'dfs nomesh: none for a mesh group');
	t.eq([ ctl.dfs_ok(cfgw, 'ap1/radio1', { has_mesh: false }), ctl.dfs_ok(cfgw, 'ap9/radio1', { has_mesh: false }),
		ctl.dfs_ok(cfgw, 'ap9/radio1', { has_mesh: true }), ctl.dfs_ok({ ...cfgw, dfs: 'off' }, 'ap9/radio1', {}) ],
		[ false, true, false, false ], 'dfs nomesh: group member, lone radio, lone mesh radio, off');

	uci.data.chanmgr.main.allow_dfs = 'nomesh';
	t.eq(ctl.config().dfs, 'nomesh', 'config: allow_dfs nomesh');
	uci.data.chanmgr.main.allow_dfs = '1';
	t.eq(ctl.config().dfs, 'all', 'config: allow_dfs 1');
	delete uci.data.chanmgr.main.allow_dfs;
	t.eq(ctl.config().dfs, 'off', 'config: allow_dfs default off');

	let r2 = plan_band('2g');
	p = r2[1];

	let ch = map(r2[0], (u) => p.best[u.id].channel);
	t.ok(ch[0] != ch[1], '2g: own APs separated');
	t.ok(index(ch, 6) < 0, '2g: avoids neighbor on 6');

	// mesh radio outside a group is locked
	delete uci.data.chanmgr.mesh;
	m = ctl.build_model(ctl.config(), st, scans);
	t.eq(m.bands['5g'].units[0].locked, 'mesh interface outside a group', 'model: lone mesh radio locked');

	// lock list
	uci.data.chanmgr.ap1.lock = [ 'radio0' ];
	m = ctl.build_model(ctl.config(), st, scans);
	t.eq(m.bands['2g'].units[0].locked, 'locked in configuration', 'model: lock option');

	// a slow agent call answered with a job is polled until its result arrives;
	// polls that fail meanwhile (radio restarting) are retried
	let polls = 0;
	let jh = { ap1: { call: (method, args) => {
		if (method == 'switch')
			return { data: { job: true } };

		polls++;

		return (polls == 1) ? { error: 'timeout' } : (polls == 2) ? { data: { state: 'running' } }
			: { data: { state: 'done', result: { ok: true, errors: [] } } };
	} } };
	t.eq(ctl.node_result(jh, 'ap1/radio1', 'switch', {}, 5), { ok: true, errors: [] }, 'job: polled until done');
	t.eq(polls, 3, 'job: polls');

	let bad = { ap1: { call: (m) => ({ data: (m == 'switch') ? { job: true } : { state: 'done', result: { ok: false, error: 'unknown radio: radio1' } } }) } };
	t.eq(ctl.node_result(bad, 'ap1/radio1', 'switch', {}, 5).errors, [ 'unknown radio: radio1' ], 'job: error reported');

	let old = { ap1: { call: () => ({ data: { ok: false, errors: [ 'CSA failed' ] } }) } };
	t.eq(ctl.node_result(old, 'ap1/radio1', 'switch', {}, 5), { ok: false, errors: [ 'CSA failed' ] }, 'job: older agent answers at once');

	let never = { ap1: { call: (m) => ({ data: (m == 'switch') ? { job: true } : { state: 'running' } }) } };
	t.eq(ctl.node_result(never, 'ap1/radio1', 'switch', {}, 0.05).ok, false, 'job: gives up after the timeout');
};
