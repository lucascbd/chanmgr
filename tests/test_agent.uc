'use strict';

// The real agent (tests/stubs shadows it for the controller tests), driven
// through fake iw/wifi commands and a stubbed ubus/uci.
let fs = require('fs');
let ubus = require('ubus');
let uci = require('uci');

return function(t) {
	let agent = loadfile(t.dir + '/../files/usr/share/ucode/chanmgr/agent.uc')();
	let run = getenv('CHANMGR_RUN_DIR');
	let set = (name, v) => fs.writefile(run + '/' + name, '' + v);
	let get = (name) => trim(fs.readfile(run + '/' + name) ?? '');
	let reset = (freq) => {
		set('freq', freq);
		set('next', freq);
		fs.unlink(run + '/iw.log');
		uci.data.wireless.radio1.channel = 'auto';
	};

	uci.data.wireless = { radio1: { '.type': 'wifi-device', band: '5g', htmode: 'HE20', channel: 'auto' } };
	ubus.objects['network.wireless'] = {
		status: () => (get('freq') == 'down') ? { radio1: { up: false } } : {
			radio1: { up: true, config: { band: '5g', htmode: 'HE20', channel: uci.data.wireless.radio1.channel },
				interfaces: [ { ifname: 'phy1-ap0', config: { mode: 'ap' } }, { ifname: 'phy1-mesh0', config: { mode: 'mesh' } } ] }
		}
	};

	let csa_works = true;

	ubus.objects['hostapd.phy1-ap0'] = {
		switch_chan: (a) => {
			// a failed multi-interface CSA leaves the radio down
			set('freq', csa_works ? a.freq : 'down');

			return {};
		}
	};

	// info
	reset(5180);
	let i = agent.info().radios.radio1;
	t.eq([ i.channel, i.has_mesh, i.ifname, length(i.channels), i.max_width ], [ 36, true, 'phy1-ap0', 2, 160 ], 'agent: info');

	// a radio checking a DFS channel for radar is left alone
	ubus.objects['hostapd.phy1-ap0'].get_status = () => ({ dfs: { cac_active: true } });
	let inf0 = agent.info();
	t.eq([ inf0.radios.radio1, inf0.down.radio1 ], [ null, 'checking the DFS channel for radar before using it' ], 'agent: radio in CAC reported down');
	t.eq(agent.survey().radios, {}, 'agent: radio in CAC not sampled');
	delete ubus.objects['hostapd.phy1-ap0'].get_status;

	// CSA works: switched and persisted
	reset(5180);
	let r = agent.switch_channel({ radio: 'radio1', channel: 149, width: 20, bcn_count: 1 });
	t.eq([ r.ok, get('freq'), uci.data.wireless.radio1.channel ], [ true, '5745', '149' ], 'agent csa: switched + persisted');
	let ch = agent.changes()[0];
	t.eq([ ch.radio, ch.from, ch.to, ch.ok, ch.how, ch.from_width ], [ 'radio1', 36, 149, true, 'csa', 20 ], 'agent: change noted');
	t.eq(ch.msg, 'clients followed the switch announcement', 'agent: success details');
	t.ok(index(get('iw.log'), 'switch freq 5745 20 5745') >= 0, 'agent csa: mesh interface switched too');

	// CSA leaves the radio down: restarted on its configured channel, not persisted
	reset(5180);
	csa_works = false;
	r = agent.switch_channel({ radio: 'radio1', channel: 149, width: 20, bcn_count: 1 });
	t.eq([ r.ok, get('freq'), uci.data.wireless.radio1.channel ], [ false, '5180', 'auto' ], 'agent csa failure: radio restarted on old channel');
	t.ok(index(get('iw.log'), 'wifi down radio1') >= 0 && index(get('iw.log'), 'wifi up radio1') >= 0, 'agent csa failure: radio restarted');
	csa_works = true;

	// restart method: persist, wifi reload, verify
	reset(5180);
	set('next', 5745);
	r = agent.switch_channel({ radio: 'radio1', channel: 149, width: 20, method: 'reload' });
	t.eq([ r.ok, get('freq'), uci.data.wireless.radio1.channel ], [ true, '5745', '149' ], 'agent reload: switched + persisted');
	t.ok(index(get('iw.log'), 'switch freq') < 0, 'agent reload: no CSA');

	// restart method works even while the radio is down (rollback)
	reset('down');
	set('next', 5180);
	r = agent.switch_channel({ radio: 'radio1', channel: 36, width: 20, method: 'reload', nowait: true });
	t.ok(r.ok, 'agent reload while down: accepted');
	t.eq(agent.confirm({ radio: 'radio1', channel: 36, timeout: 2 }).ok, true, 'agent reload while down: confirmed');
	t.eq(uci.data.wireless.radio1.channel, '36', 'agent reload while down: persisted');

	t.eq(agent.switch_channel({ radio: 'radio9', channel: 36 }).ok, false, 'agent: unknown radio refused');

	// the group entry survives into the confirmation (it may run in a job)
	reset(5180);
	set('next', 5745);
	agent.switch_channel({ radio: 'radio1', channel: 149, width: 20, method: 'reload', nowait: true });
	agent.confirm({ radio: 'radio1', channel: 149, width: 20, timeout: 2 });
	t.eq([ agent.changes()[0].from, agent.changes()[0].to, agent.changes()[0].how ], [ 36, 149, 'group' ], 'agent: group switch noted with its origin');

	// jobs: slow calls through rpcd run detached and are polled
	let rundir = getenv('CHANMGR_RUN_DIR');
	t.eq(agent.job('radio1').state, 'none', 'job: none yet');
	t.eq(agent.job_start('format', { radio: 'radio1' }).ok, false, 'job: unknown kind refused');
	t.eq(agent.job_start('switch', { radio: '../x' }).ok, false, 'job: bad radio name refused');

	reset(5180);
	set('next', 5745);
	let res = agent.job_run('switch', { radio: 'radio1', channel: 149, width: 20, method: 'reload' });
	let jb = agent.job('radio1');
	t.eq([ res.ok, jb.state, jb.kind, jb.result.ok ], [ true, 'done', 'switch', true ], 'job: result kept for the controller');

	fs.writefile(rundir + '/job-radio1.json', sprintf('%J', { kind: 'confirm', state: 'running', ts: time(), pid: 999999 }));
	jb = agent.job('radio1');
	t.eq([ jb.state, jb.result.ok ], [ 'failed', false ], 'job: dead process reported as failed');

	fs.writefile(rundir + '/job-radio1.json', sprintf('%J', { kind: 'confirm', state: 'running', ts: time(), pid: +fs.readlink('/proc/self') }));
	t.eq(agent.job_start('confirm', { radio: 'radio1' }).ok, false, 'job: one at a time per radio');
	fs.unlink(rundir + '/job-radio1.json');

	// a radio that is down is reported, not silently dropped
	reset('down');
	let inf = agent.info();
	t.eq([ inf.radios.radio1, inf.down.radio1 ], [ null, 'radio is down' ], 'agent: down radio reported');

	// width changes are stored as htmode, keeping the PHY family
	uci.data.wireless.radio1.htmode = 'HE40';
	agent.persist('radio1', 149, 80);
	t.eq([ uci.data.wireless.radio1.channel, uci.data.wireless.radio1.htmode ], [ '149', 'HE80' ], 'agent: width persisted as htmode');
	agent.persist('radio1', 149, 80);
	t.eq(uci.data.wireless.radio1.htmode, 'HE80', 'agent: unchanged width left alone');
	uci.data.wireless.radio1.htmode = 'HE20';

	// changes are kept across reboots; "Clear history" removes them
	let keep = getenv('CHANMGR_PERSIST_DIR');

	t.ok(require('fs').stat(keep + '/changes.json'), 'agent: changes stored in the persistent dir');
	agent.clear_changes();
	t.eq(agent.changes(), [], 'agent: changes cleared');
};
