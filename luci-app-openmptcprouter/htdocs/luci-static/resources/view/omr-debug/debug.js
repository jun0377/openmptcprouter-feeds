'use strict';

'require view';
'require rpc';
'require poll';

var callStatus = rpc.declare({
	object: 'omr-debug',
	method: 'status',
	expect: {}
});

var callHistory = rpc.declare({
	object: 'omr-debug',
	method: 'history',
	params: ['link', 'limit'],
	expect: {}
});

var STATE_TEXT = { up: '在线', degraded: '降级', down: '离线' };
var STATE_COLOR = { up: '#1fa971', degraded: '#e0a018', down: '#e05252' };
var RANGE_OPTIONS = [
	{ sec: 300, label: '近 5 分钟' },
	{ sec: 900, label: '近 15 分钟' },
	{ sec: 3600, label: '近 1 小时' }
];

function pad2(n) {
	return (n < 10 ? '0' : '') + n;
}

function fmtTime(ts) {
	if (!ts)
		return '--';
	var d = new Date(ts * 1000);
	return pad2(d.getHours()) + ':' + pad2(d.getMinutes()) + ':' + pad2(d.getSeconds());
}

function fmtNum(v, digits, suffix) {
	if (v === null || v === undefined || isNaN(Number(v)))
		return '--';
	return Number(v).toFixed(digits) + (suffix || '');
}

function displayName(probe) {
	return probe && probe.name === 'omrvpn' ? '聚合隧道' : (probe ? probe.name : '');
}

function sortProbes(probes) {
	return (probes || []).slice().sort(function(a, b) {
		if (a.name === 'omrvpn' && b.name !== 'omrvpn') return -1;
		if (b.name === 'omrvpn' && a.name !== 'omrvpn') return 1;
		return String(a.name).localeCompare(String(b.name));
	});
}

function stateClass(state) {
	return state === 'up' ? 'up' : (state === 'degraded' ? 'degraded' : 'down');
}

function niceMax(value) {
	if (!isFinite(value) || value <= 0) return 50;
	var exp = Math.floor(Math.log(value) / Math.LN10);
	var base = Math.pow(10, exp);
	var n = value / base;
	var m = n <= 1 ? 1 : (n <= 2 ? 2 : (n <= 5 ? 5 : 10));
	return m * base;
}

function drawLinkChart(canvas, samples, opts) {
	var dpr = window.devicePixelRatio || 1;
	var rect = canvas.getBoundingClientRect();
	var W = Math.max(320, Math.round(rect.width || canvas.clientWidth || 600));
	var H = Math.max(200, Math.round(rect.height || 220));
	canvas.width = Math.round(W * dpr);
	canvas.height = Math.round(H * dpr);
	var ctx = canvas.getContext('2d');
	ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
	ctx.clearRect(0, 0, W, H);

	var padL = 50, padR = 46, padT = 18, padB = 52;
	var plotW = W - padL - padR;
	var plotH = H - padT - padB;

	ctx.font = '11px sans-serif';
	if (!samples || samples.length === 0) {
		ctx.fillStyle = '#7a90a3';
		ctx.textAlign = 'center';
		ctx.textBaseline = 'middle';
		ctx.fillText('暂无历史采样数据（等待 tcp-probe 写入 /opt/db/tcp-probe）', W / 2, H / 2);
		return;
	}

	var list = samples.slice().sort(function(a, b) { return a.ts - b.ts; });
	var maxTs = list[list.length - 1].ts;
	var windowSec = opts && opts.windowSec ? opts.windowSec : 300;
	var minTsAllowed = maxTs - windowSec;
	list = list.filter(function(s) { return s.ts >= minTsAllowed; });
	if (list.length === 0)
		list = [samples[samples.length - 1]];
	var minTs = Math.max(minTsAllowed, list[0].ts);
	if (maxTs === minTs) maxTs = minTs + 1;

	function xOf(ts) {
		return padL + (ts - minTs) / (maxTs - minTs) * plotW;
	}

	var maxRtt = 20;
	list.forEach(function(s) {
		['rtt_ewma_ms', 'rtt_ms'].forEach(function(k) {
			var v = Number(s[k]);
			if (isFinite(v) && v > maxRtt) maxRtt = v;
		});
	});
	maxRtt = niceMax(maxRtt * 1.15);

	// 网格与坐标轴
	ctx.lineWidth = 1;
	ctx.strokeStyle = '#e4edf5';
	ctx.fillStyle = '#768da1';
	ctx.textBaseline = 'middle';
	var i;
	for (i = 0; i <= 4; i++) {
		var y = padT + plotH * i / 4;
		ctx.beginPath();
		ctx.moveTo(padL, y + 0.5);
		ctx.lineTo(padL + plotW, y + 0.5);
		ctx.stroke();
		ctx.textAlign = 'right';
		ctx.fillText(Math.round(maxRtt * (1 - i / 4)) + ' ms', padL - 8, y);
		ctx.textAlign = 'left';
		ctx.fillText(Math.round(100 * (1 - i / 4)) + '%', padL + plotW + 8, y);
	}

	// 时间轴刻度
	ctx.textAlign = 'center';
	ctx.textBaseline = 'top';
	for (i = 0; i <= 4; i++) {
		var t = minTs + (maxTs - minTs) * i / 4;
		var x = padL + plotW * i / 4;
		ctx.fillStyle = '#768da1';
		ctx.fillText(fmtTime(t), Math.min(Math.max(x, padL + 22), padL + plotW - 22), padT + plotH + 24);
	}

	// 丢包（右轴）区域 + 折线
	ctx.save();
	ctx.beginPath();
	ctx.rect(padL, padT, plotW, plotH);
	ctx.clip();
	list.forEach(function(s, idx) {
		var x = xOf(s.ts);
		var y = padT + plotH * (1 - Math.min(100, Number(s.loss_pct) || 0) / 100);
		if (idx === 0) ctx.moveTo(x, y);
		else ctx.lineTo(x, y);
	});
	ctx.strokeStyle = 'rgba(255, 138, 61, 0.9)';
	ctx.lineWidth = 1.6;
	ctx.stroke();
	ctx.lineTo(padL + plotW, padT + plotH);
	ctx.lineTo(padL, padT + plotH);
	ctx.closePath();
	var lossGrad = ctx.createLinearGradient(0, padT, 0, padT + plotH);
	lossGrad.addColorStop(0, 'rgba(255, 138, 61, 0.16)');
	lossGrad.addColorStop(1, 'rgba(255, 138, 61, 0.02)');
	ctx.fillStyle = lossGrad;
	ctx.fill();

	// RTT 主曲线（EWMA 优先，空值回退 rtt）
	var points = [];
	list.forEach(function(s) {
		var v = s.rtt_ewma_ms;
		if (v === null || v === undefined) v = s.rtt_ms;
		if (v === null || v === undefined || !isFinite(Number(v))) return;
		points.push({ x: xOf(s.ts), y: padT + plotH * (1 - Math.min(maxRtt, Number(v)) / maxRtt) });
	});
	if (points.length > 0) {
		ctx.beginPath();
		points.forEach(function(p, idx) {
			if (idx === 0) ctx.moveTo(p.x, p.y);
			else ctx.lineTo(p.x, p.y);
		});
		ctx.strokeStyle = '#1f8fff';
		ctx.lineWidth = 2.2;
		ctx.lineJoin = 'round';
		ctx.stroke();

		ctx.lineTo(points[points.length - 1].x, padT + plotH);
		ctx.lineTo(points[0].x, padT + plotH);
		ctx.closePath();
		var rttGrad = ctx.createLinearGradient(0, padT, 0, padT + plotH);
		rttGrad.addColorStop(0, 'rgba(31, 143, 255, 0.25)');
		rttGrad.addColorStop(1, 'rgba(31, 143, 255, 0.02)');
		ctx.fillStyle = rttGrad;
		ctx.fill();
	}
	ctx.restore();

	// 底部状态色带
	var bandY = padT + plotH + 8;
	var bandH = 10;
	ctx.save();
	ctx.beginPath();
	ctx.rect(padL, bandY, plotW, bandH);
	ctx.clip();
	var segStart = list[0].ts;
	for (i = 1; i <= list.length; i++) {
		var endTs = (i < list.length) ? list[i].ts : maxTs;
		var prev = list[i - 1];
		ctx.fillStyle = STATE_COLOR[prev.state] || '#9fb2c2';
		ctx.fillRect(xOf(segStart), bandY, Math.max(1, xOf(endTs) - xOf(segStart)), bandH);
		segStart = endTs;
	}
	ctx.restore();
}

return view.extend({
	load: function() {
		return callStatus();
	},

	render: function(data) {
		var self = this;
		this.windowSec = this.windowSec || 300;
		this.status = data || { probes: [] };
		this.histories = this.histories || {};
		this.root = E('div', { 'class': 'omr-debug' });

		if (!this.cssAdded) {
			document.querySelector('head').appendChild(E('link', {
				'rel': 'stylesheet',
				'type': 'text/css',
				'href': L.resource('view/omr-debug/debug.css')
			}));
			this.cssAdded = true;
		}

		this.rebuild();
		window.requestAnimationFrame(function() {
			self.loadHistories().then(function() { self.rebuild(); });
		});
		poll.add(function() { return self.refresh(); }, 5);

		return this.root;
	},

	loadHistories: function() {
		var self = this;
		var probes = sortProbes(this.status && this.status.probes);
		var tasks = probes.map(function(p) {
			return L.resolveDefault(callHistory(p.name, 5000), { samples: [] }).then(function(res) {
				self.histories[p.name] = (res && res.samples) ? res.samples : [];
			});
		});
		return Promise.all(tasks);
	},

	refresh: function() {
		var self = this;
		return L.resolveDefault(callStatus(), { probes: [] }).then(function(data) {
			self.status = data || { probes: [] };
			return self.loadHistories();
		}).then(function() {
			self.rebuild();
		});
	},

	rebuild: function() {
		var self = this;
		while (this.root.firstChild)
			this.root.removeChild(this.root.firstChild);

		var probes = sortProbes(this.status && this.status.probes);
		var counts = { up: 0, degraded: 0, down: 0 };
		probes.forEach(function(p) {
			counts[stateClass(p.state)] = (counts[stateClass(p.state)] || 0) + 1;
		});

		// 顶部概览
		this.root.appendChild(E('div', { 'class': 'od-hero' }, [
			E('div', {}, [
				E('h2', {}, ['调试 · 链路网络状态']),
				E('p', { 'class': 'od-sub' }, ['聚合隧道与各链路持久 TCP 探测（tcp-probe）实时状态与历史曲线'])
			]),
			E('div', { 'class': 'od-hero-stats' }, [
				E('div', { 'class': 'od-stat' }, [E('span', {}, ['探测对象']), E('b', {}, [String(probes.length)])]),
				E('div', { 'class': 'od-stat ok' }, [E('span', {}, ['在线']), E('b', {}, [String(counts.up || 0)])]),
				E('div', { 'class': 'od-stat warn' }, [E('span', {}, ['降级']), E('b', {}, [String(counts.degraded || 0)])]),
				E('div', { 'class': 'od-stat bad' }, [E('span', {}, ['离线']), E('b', {}, [String(counts.down || 0)])])
			])
		]));

		// 工具栏
		var rangeBtns = RANGE_OPTIONS.map(function(opt) {
			return E('button', {
				'class': self.windowSec === opt.sec ? 'active' : '',
				'onclick': function(ev) {
					ev.preventDefault();
					self.windowSec = opt.sec;
					self.rebuild();
				}
			}, [opt.label]);
		});
		this.root.appendChild(E('div', { 'class': 'od-toolbar' }, [
			E('div', { 'class': 'od-range' }, rangeBtns),
			E('button', {
				'class': 'od-refresh',
				'onclick': function(ev) {
					ev.preventDefault();
					self.refresh();
				}
			}, ['立即刷新']),
			E('span', { 'class': 'od-updated' }, ['更新于 ' + fmtTime(this.status && this.status.updated) + ' · 每 5 秒自动刷新'])
		]));

		if (probes.length === 0) {
			this.root.appendChild(E('div', { 'class': 'od-empty' }, ['暂无 tcp-probe 状态数据，请确认 tcp-probe 服务已启动']));
			return;
		}

		// 状态卡片
		var cards = E('div', { 'class': 'od-cards' });
		probes.forEach(function(p) {
			var cls = stateClass(p.state);
			var servers = p.servers || [];
			cards.appendChild(E('div', { 'class': 'od-card state-' + cls }, [
				E('div', { 'class': 'od-card-head' }, [
					E('div', {}, [
						E('div', { 'class': 'od-card-title' }, [displayName(p)]),
						E('div', { 'class': 'od-card-sub' }, [(p.device || '-') + ' · ' + servers.length + ' 个服务器连接'])
					]),
					E('span', { 'class': 'od-pill ' + cls }, [STATE_TEXT[cls] || p.state])
				]),
				E('div', { 'class': 'od-metrics' }, [
					E('div', { 'class': 'od-metric' }, [E('span', {}, ['RTT']), E('b', {}, [fmtNum(p.rtt_ms, 1, ' ms')])]),
					E('div', { 'class': 'od-metric' }, [E('span', {}, ['平滑 RTT']), E('b', {}, [fmtNum(p.rtt_ewma_ms, 1, ' ms')])]),
					E('div', { 'class': 'od-metric' }, [E('span', {}, ['抖动']), E('b', {}, [fmtNum(p.jitter_ms, 1, ' ms')])]),
					E('div', { 'class': 'od-metric' }, [E('span', {}, ['丢包']), E('b', {}, [fmtNum(p.loss_pct, 1, '%')])])
				]),
				E('div', { 'class': 'od-servers' }, servers.map(function(s) {
					return E('span', { 'class': 'od-server-chip' },
						[(s.server || '?') + ':' + (s.port || '') + ' · ' + (STATE_TEXT[stateClass(s.state)] || s.state) +
						 ' · 重传 ' + (s.retrans !== undefined ? s.retrans : '-')]);
				}))
			]));
		});
		this.root.appendChild(cards);

		// 历史图表
		var charts = E('div', { 'class': 'od-charts' });
		probes.forEach(function(p) {
			var cls = stateClass(p.state);
			var canvas = E('canvas', { 'data-link': p.name });
			var samples = self.histories[p.name] || [];
			var card = E('div', { 'class': 'od-chart-card' }, [
				E('div', { 'class': 'od-chart-head' }, [
					E('span', { 'class': 'od-pill ' + cls }, [STATE_TEXT[cls] || p.state]),
					E('span', { 'class': 'od-chart-name' }, [displayName(p)]),
					E('span', { 'class': 'od-chart-meta' }, [(p.device || '-') + ' · 采样 ' + samples.length + ' 点']),
					E('span', { 'class': 'od-legend' }, [
						E('span', {}, [E('i', { 'style': 'background:#1f8fff' }), 'RTT (ms)']),
						E('span', {}, [E('i', { 'style': 'background:#ff8a3d' }), '丢包 (%)']),
						E('span', {}, [E('i', { 'style': 'background:#1fa971' }), '在线']),
						E('span', {}, [E('i', { 'style': 'background:#e0a018' }), '降级']),
						E('span', {}, [E('i', { 'style': 'background:#e05252' }), '离线'])
					])
				]),
				E('div', { 'class': 'od-canvas-wrap' }, [canvas])
			]);
			charts.appendChild(card);
		});
		this.root.appendChild(charts);

		window.requestAnimationFrame(function() {
			var canvases = self.root.querySelectorAll('canvas[data-link]');
			for (var i = 0; i < canvases.length; i++) {
				var c = canvases[i];
				drawLinkChart(c, self.histories[c.getAttribute('data-link')] || [], { windowSec: self.windowSec });
			}
		});
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
