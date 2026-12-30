angular.module('beamng.apps')
.directive('earthRally', [function () {
  var STYLE =
    '<style>' +
    '.er-root{box-sizing:border-box;width:100%;height:100%;background:transparent!important;box-shadow:none!important;overflow:visible!important;font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif;color:#f8fafc;font-size:12px;line-height:1.3}' +
    '.er-root *{box-sizing:border-box}.er-panel::-webkit-scrollbar{width:5px}.er-panel::-webkit-scrollbar-thumb{background:rgba(255,255,255,.2);border-radius:3px}' +
    '.er-panel{pointer-events:auto;width:100%;max-height:100%;overflow-y:auto;background:rgba(11,14,19,.93);border:1px solid rgba(255,255,255,.13);border-left:3px solid #ff6b00;border-radius:4px;box-shadow:0 8px 24px rgba(0,0,0,.55)}' +
    '.er-min{pointer-events:auto;width:100%;display:flex;align-items:center;justify-content:space-between;gap:8px;padding:6px 8px;background:rgba(11,14,19,.93);border:1px solid rgba(255,255,255,.14);border-left:3px solid #ff6b00;border-radius:4px;box-shadow:0 6px 18px rgba(0,0,0,.5)}' +
    '.er-min-l{display:flex;align-items:center;gap:7px;min-width:0;flex:1}.er-dot{width:7px;height:7px;border-radius:50%;flex-shrink:0;background:#34d399}.er-dot.live{background:#ff6b00;box-shadow:0 0 6px #ff6b00}' +
    '.er-tag{font-size:10px;font-weight:800;letter-spacing:.08em;color:#fb923c;flex-shrink:0}.er-min-time{font-size:15px;font-weight:800;font-variant-numeric:tabular-nums;width:72px;flex-shrink:0}' +
    '.er-min-meta{font-size:11px;color:#cbd5e1;font-variant-numeric:tabular-nums;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;min-width:0;flex:1}' +
    '.er-hdr{display:flex;align-items:center;justify-content:space-between;gap:6px;padding:7px 9px;background:rgba(255,255,255,.03);border-bottom:1px solid rgba(255,255,255,.1)}' +
    '.er-hdr-l{display:flex;align-items:center;gap:7px;min-width:0}.er-title{font-size:12px;font-weight:900;letter-spacing:.09em;text-transform:uppercase;white-space:nowrap}' +
    '.er-badge{display:inline-block;width:54px;text-align:center;padding:2px 0;font-size:10px;font-weight:800;letter-spacing:.05em;text-transform:uppercase;border-radius:3px;border:1px solid rgba(255,255,255,.18);background:rgba(255,255,255,.08);color:#cbd5e1;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;flex-shrink:0}' +
    '.er-badge.live{background:rgba(255,107,0,.22);border-color:rgba(255,107,0,.55);color:#fb923c}.er-badge.ready{background:rgba(16,185,129,.18);border-color:rgba(16,185,129,.45);color:#34d399}' +
    '.er-badge.cd{background:rgba(245,158,11,.22);border-color:rgba(245,158,11,.55);color:#fcd34d}.er-badge.gold{background:rgba(250,204,21,.22);border-color:rgba(250,204,21,.55);color:#facc15}' +
    '.er-body{padding:8px 9px;display:flex;flex-direction:column;gap:7px}' +
    '.er-btn{display:inline-flex;align-items:center;justify-content:center;gap:4px;height:26px;padding:0 7px;background:rgba(255,255,255,.07);border:1px solid rgba(255,255,255,.14);border-radius:3px;color:#e2e8f0;font-size:11px;font-weight:600;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;cursor:pointer;font-family:inherit}' +
    '.er-btn:hover:not(:disabled){background:rgba(255,255,255,.15);border-color:rgba(255,255,255,.28)}.er-btn:disabled{opacity:.36;cursor:default}.er-btn.icon{width:24px;height:24px;padding:0;font-size:13px;font-weight:800;flex-shrink:0}' +
    '.er-btn.primary{background:linear-gradient(135deg,#ff6b00,#ea580c);border-color:#fb923c;color:#fff;font-weight:800;text-transform:uppercase;letter-spacing:.05em}.er-btn.primary:hover:not(:disabled){filter:brightness(1.09)}' +
    '.er-btn.danger:not(:disabled){background:linear-gradient(135deg,#dc2626,#b91c1c);border-color:#f87171;color:#fff;font-weight:700}.er-btn.active{border-color:#ff6b00;background:rgba(255,107,0,.18);color:#fdba74}' +
    '.er-stage-btn{width:100%;justify-content:space-between;text-align:left;height:27px;padding:0 8px}.er-stage-txt{overflow:hidden;text-overflow:ellipsis;white-space:nowrap;min-width:0;flex:1}' +
    '.er-stage-list{margin-top:3px;max-height:120px;overflow-y:auto;background:rgba(5,7,10,.96);border:1px solid rgba(255,255,255,.16);border-radius:3px}' +
    '.er-stage-opt{display:block;width:100%;text-align:left;padding:5px 8px;background:transparent;border:0;border-bottom:1px solid rgba(255,255,255,.06);color:#e2e8f0;font-size:11px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;cursor:pointer;font-family:inherit}.er-stage-opt:hover{background:rgba(255,107,0,.22);color:#fff}' +
    '.er-card{background:rgba(0,0,0,.42);border:1px solid rgba(255,255,255,.1);border-radius:3px;padding:7px 8px;display:flex;flex-direction:column;gap:5px}.er-hero{display:flex;align-items:baseline;justify-content:space-between;gap:8px}' +
    '.er-timer{font-size:25px;font-weight:900;font-variant-numeric:tabular-nums;letter-spacing:-.02em;line-height:1;color:#fff;white-space:nowrap}' +
    '.er-hero-r{width:116px;flex-shrink:0;text-align:right;font-size:11px;font-variant-numeric:tabular-nums;color:#cbd5e1;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}' +
    '.er-bar{height:4px;width:100%;background:rgba(255,255,255,.1);border-radius:2px;overflow:hidden}.er-bar-fill{height:100%;background:linear-gradient(90deg,#ff6b00,#facc15)}' +
    '.er-meta{font-size:11px;color:#cbd5e1;font-variant-numeric:tabular-nums;display:flex;justify-content:space-between;gap:6px}.er-par{font-size:11px;color:#cbd5e1;font-variant-numeric:tabular-nums;line-height:1.35}' +
    '.er-race{background:rgba(56,189,248,.09);border:1px solid rgba(56,189,248,.26);border-radius:3px;padding:6px 8px;display:flex;flex-direction:column;gap:3px;font-size:11px;font-variant-numeric:tabular-nums}' +
    '.er-msg{min-height:32px;padding:5px 7px;background:rgba(255,255,255,.04);border-left:2px solid rgba(255,255,255,.22);border-radius:2px;font-size:11px;color:#e2e8f0;line-height:1.35}.er-msg.err{border-left-color:#f87171;background:rgba(220,38,38,.14);color:#fecaca}' +
    '.er-warn{padding:4px 7px;background:rgba(245,158,11,.14);border-left:2px solid #f59e0b;border-radius:2px;font-size:11px;color:#fde68a}' +
    '.er-grid3{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:5px}.er-grid2{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:5px}' +
    '.er-drawer{background:rgba(0,0,0,.44);border:1px solid rgba(255,255,255,.12);border-radius:3px;padding:7px 8px;display:flex;flex-direction:column;gap:5px;font-size:11px}' +
    '.er-subdrawer{margin-top:3px;background:rgba(0,0,0,.38);border:1px solid rgba(255,255,255,.1);border-radius:3px;padding:6px 7px;display:flex;flex-direction:column;gap:5px}' +
    '.er-row{display:flex;align-items:center;justify-content:space-between;gap:6px;min-height:24px}.er-lbl{color:#cbd5e1;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;min-width:0;flex:1}' +
    '.er-step{display:inline-grid;grid-template-columns:24px 48px 24px;gap:3px;align-items:center;flex-shrink:0}.er-step .er-btn{height:22px;padding:0;font-size:12px;font-weight:700}.er-val{text-align:center;font-variant-numeric:tabular-nums;color:#f8fafc;white-space:nowrap}' +
    '.er-cycle{width:124px;height:22px;flex-shrink:0}.er-tog{width:100%;height:24px;justify-content:space-between;padding:0 6px}' +
    '.er-pill{display:inline-block;width:30px;text-align:center;font-size:10px;font-weight:800;border-radius:2px;flex-shrink:0}.er-pill.on{color:#34d399}.er-pill.off{color:#64748b}' +
    '.er-good{color:#34d399;font-weight:700}.er-bad{color:#fb7185;font-weight:700}.er-gold{color:#facc15;font-weight:700}.er-sky{color:#7dd3fc}' +
    '</style>'

  return {
    template:
      '<div class="bngApp er-root" ng-style="minimized ? {\'pointer-events\':\'none\'} : {}">' +
        STYLE +
        '<div class="er-min" ng-if="minimized">' +
          '<div class="er-min-l">' +
            '<span class="er-dot" ng-class="{live: active}"></span>' +
            '<span class="er-tag">RALLY</span>' +
            '<span class="er-min-time">{{ timer }}</span>' +
            '<span class="er-min-meta">' +
              '<span ng-if="data.state === \'countdown\'">T-{{ data.countdown }}</span>' +
              '<span ng-if="data.state === \'running\'">CP {{ data.nextCheckpoint }}/{{ data.checkpointCount }}' +
                '<span ng-if="data.splitDelta != null" ng-class="data.splitDelta < 0 ? \'er-good\' : \'er-bad\'"> {{ formatDelta(data.splitDelta) }}</span>' +
              '</span>' +
              '<span ng-if="data.state !== \'running\' && data.state !== \'countdown\' && data.parMedal" class="er-gold">{{ data.parMedal }}</span>' +
              '<span ng-if="data.state !== \'running\' && data.state !== \'countdown\' && !data.parMedal">{{ selectedStageName() }}</span>' +
            '</span>' +
          '</div>' +
          '<button class="er-btn icon" ng-click="toggleMinimize()" title="Expand Earth Rally" aria-label="Expand">+</button>' +
        '</div>' +
        '<div class="er-panel" ng-if="!minimized">' +
          '<div class="er-hdr">' +
            '<div class="er-hdr-l">' +
              '<span class="er-title">Earth Rally</span>' +
              '<span class="er-badge" ng-class="statusBadgeClass()">{{ statusBadgeText() }}</span>' +
            '</div>' +
            '<button class="er-btn icon" ng-click="toggleMinimize()" title="Minimize Earth Rally" aria-label="Minimize">&#8722;</button>' +
          '</div>' +
          '<div class="er-body">' +
            '<div>' +
              '<button class="er-btn er-stage-btn" ng-click="toggleStages()" ng-disabled="busy || active" ' +
                'aria-haspopup="true" aria-expanded="{{stageMenuOpen}}">' +
                '<span class="er-stage-txt">{{ selectedStageName() }}</span><span>&#9662;</span>' +
              '</button>' +
              '<div class="er-stage-list" ng-if="stageMenuOpen">' +
                '<button class="er-stage-opt er-sky" ng-click="selectStage(0)">{{ gpsStageLabel() }}</button>' +
                '<button class="er-stage-opt" ng-repeat="s in stages track by s.index" ng-click="selectStage(s.index)">{{ s.name }}</button>' +
              '</div>' +
            '</div>' +
            '<div class="er-card">' +
              '<div class="er-hero">' +
                '<div class="er-timer">{{ timer }}</div>' +
                '<div class="er-hero-r">' +
                  '<div ng-if="data.state === \'countdown\'" class="er-gold">Starting in {{ data.countdown }}</div>' +
                  '<div ng-if="data.state === \'running\'">Checkpoint {{ data.nextCheckpoint }} / {{ data.checkpointCount }}</div>' +
                  '<div ng-if="data.parMedal" class="er-gold">Medal: {{ data.parMedal }}</div>' +
                '</div>' +
              '</div>' +
              '<div class="er-bar"><div class="er-bar-fill" ng-style="{width: progressPct() + \'%\'}"></div></div>' +
              '<div class="er-meta" ng-if="data.bestTime != null"><span>Personal best:</span><span>{{ formatTime(data.bestTime) }}</span></div>' +
              '<div class="er-meta" ng-if="data.splitIndex">' +
                '<span>Checkpoint {{ data.splitIndex }} vs previous best:</span>' +
                '<span ng-class="data.splitDelta == null ? \'\' : (data.splitDelta < 0 ? \'er-good\' : \'er-bad\')">' +
                  '{{ data.splitDelta == null ? "--" : formatDelta(data.splitDelta) }}</span>' +
              '</div>' +
              '<div class="er-meta er-bad" ng-if="data.penalty > 0"><span>Penalties:</span><span>+{{ formatTime(data.penalty) }}</span></div>' +
              '<div class="er-par" ng-if="data.parTarget">' +
                '<span style="color:#facc15">Gold {{ formatTime(data.parTarget.gold) }}</span> &middot; ' +
                '<span style="color:#cbd5e1">Silver {{ formatTime(data.parTarget.silver) }}</span> &middot; ' +
                '<span style="color:#d97706">Bronze {{ formatTime(data.parTarget.bronze) }}</span>' +
                '<span style="color:#94a3b8"> ({{ data.parTarget.className || "?" }}<span ng-if="data.parTarget.pi"> PI {{ data.parTarget.pi | number:0 }}</span>, {{ data.parTarget.avgKmh | number:0 }} km/h)</span>' +
              '</div>' +
            '</div>' +
            '<div class="er-race" ng-if="data.watchMode || data.loggingRival || (data.race && (data.race.active || data.race.result || data.race.note || (data.race.standings && data.race.standings.length > 2)))">' +
              '<div ng-if="data.watchMode" class="er-sky">Watching AI &middot; crashes: {{ data.aiTest.crashes || 0 }}</div>' +
              '<div ng-if="data.loggingRival && !data.watchMode" class="er-sky">Logging Rival #1 &middot; crashes: {{ data.aiTest.crashes || 0 }}</div>' +
              '<div ng-if="data.race.active && data.race.count > 1" style="font-weight:700">' +
                'Pos {{ data.race.position }} / {{ data.race.total }}' +
                '<span ng-if="data.race.aheadGap != null"> &middot; {{ formatGap(data.race.aheadGap) }}</span>' +
                '<span ng-if="data.race.behindGap != null"> &middot; {{ formatGap(data.race.behindGap) }}</span>' +
              '</div>' +
              '<div ng-if="data.race.active && !(data.race.count > 1) && data.race.state === \'racing\'">Rival: ' +
                '{{ data.race.holding ? "waiting for you" : formatGap(data.race.gap) }}' +
                '<span ng-if="!data.race.holding && data.race.speedCap != null"> &middot; cap {{ formatSpeed(data.race.speedCap) }}</span>' +
                ' &middot; checkpoint {{ data.race.checkpoints }} / {{ data.checkpointCount }}</div>' +
              '<div ng-if="data.race.active && !(data.race.count > 1) && data.race.state === \'finished\'">Rival finished: {{ formatTime(data.race.finishTime) }}</div>' +
              '<div ng-if="data.race.active && !(data.race.count > 1) && data.race.delta != null">Checkpoint vs rival: {{ formatDelta(data.race.delta) }}</div>' +
              '<div ng-if="data.race.result" class="er-gold">{{ data.race.result }}</div>' +
              '<div ng-if="data.race.standings && data.race.standings.length > 2">' +
                '<div ng-repeat="row in data.race.standings track by $index" ng-style="row.isPlayer ? {\'font-weight\':\'bold\',\'color\':\'#7dd3fc\'} : {}">' +
                  '{{ $index + 1 }}. {{ row.name }}<span ng-if="row.className"> [{{ row.className }}]</span>: ' +
                  '{{ row.finished ? formatTime(row.finishTime) : (row.lost ? "DNF" : (row.gap != null ? formatGap(row.gap) : "racing")) }}' +
                '</div>' +
              '</div>' +
              '<div ng-if="data.race.note" style="color:#ffcb60">{{ data.race.note }}</div>' +
            '</div>' +
            '<div class="er-meta" style="color:#94a3b8">' +
              '<span>Mode: {{ rivalCount() === 0 ? \'Time Trial\' : rivalCount() + (rivalCount() === 1 ? \' Rival\' : \' Rivals\') + \' (\' + opponentModeLabel() + \')\' }}</span>' +
            '</div>' +
            '<div class="er-msg" ng-class="{err: !!error}">{{ error || displayMessage() }}</div>' +
            '<div class="er-warn" ng-if="data.scoreWarning">{{ data.scoreWarning }}</div>' +
            '<div class="er-warn" ng-if="data.aiTest && data.aiTest.warning">{{ data.aiTest.warning }}</div>' +
            '<div class="er-grid3">' +
              '<button class="er-btn primary" ng-click="action(\'start\')" ng-disabled="busy || !canStart()">Start</button>' +
              '<button class="er-btn" ng-click="action(\'teleport\')" ng-disabled="busy || active || !canTeleport()">Teleport</button>' +
              '<button class="er-btn danger" ng-click="action(\'cancel\')" ng-disabled="busy || (!active && !data.held)">Cancel</button>' +
            '</div>' +
            '<div class="er-grid2">' +
              '<button class="er-btn" ng-click="action(\'estimatePar\')" ng-disabled="busy || !data.routeReady">Estimate Par</button>' +
              '<button class="er-btn" ng-click="action(\'teleportForward\')" ng-disabled="busy || !canTeleportForward()" title="Teleport 50 m forward along route (no map reload)">+50m Fwd</button>' +
              '<button class="er-btn" ng-class="{active: showCodriverMenu}" ng-click="toggleCodriverMenu()">Co-Driver</button>' +
              '<button class="er-btn" ng-class="{active: showAiMenu}" ng-click="toggleAiMenu()">AI Menu</button>' +
            '</div>' +
            '<div class="er-drawer" ng-if="showCodriverMenu">' +
              '<div class="er-row">' +
                '<span class="er-lbl">Pacenotes <span ng-if="data.pacenotes && data.pacenotes.noteCount > 0" style="color:#94a3b8">({{ data.pacenotes.noteCount }} calls)</span></span>' +
                '<button class="er-btn" style="width:52px;height:22px" ng-click="togglePacenotes()" ng-disabled="busy">' +
                  '<span class="er-pill" ng-class="pacenoteVal(\'enabled\', true) ? \'on\' : \'off\'">{{ pacenoteVal(\'enabled\', true) ? \'On\' : \'Off\' }}</span>' +
                '</button>' +
              '</div>' +
              '<div class="er-row"><span class="er-lbl">Voice</span>' +
                '<button class="er-btn er-cycle" ng-click="cycleVoice()" ng-disabled="busy">{{ voiceLabel() }}</button></div>' +
              '<div class="er-row"><span class="er-lbl">Style</span>' +
                '<button class="er-btn er-cycle" ng-click="toggleStyle()" ng-disabled="busy">{{ styleLabel() }}</button></div>' +
              '<div class="er-row"><span class="er-lbl">Timing lead</span>' +
                '<div class="er-step">' +
                  '<button class="er-btn" ng-click="stepLeadTime(-0.25)" ng-disabled="busy">-</button>' +
                  '<span class="er-val">{{ pacenoteVal(\'leadTime\', 3.5) | number:2 }}s</span>' +
                  '<button class="er-btn" ng-click="stepLeadTime(0.25)" ng-disabled="busy">+</button>' +
                '</div></div>' +
              '<div class="er-grid2">' +
                '<button class="er-btn er-tog" ng-click="togglePaceAudio()" ng-disabled="busy"><span>Audio</span>' +
                  '<span class="er-pill" ng-class="pacenoteVal(\'audioEnabled\', true) ? \'on\' : \'off\'">{{ pacenoteVal(\'audioEnabled\', true) ? \'On\' : \'Off\' }}</span></button>' +
                '<button class="er-btn er-tog" ng-click="togglePaceVisual()" ng-disabled="busy"><span>Visuals</span>' +
                  '<span class="er-pill" ng-class="pacenoteVal(\'visualEnabled\', true) ? \'on\' : \'off\'">{{ pacenoteVal(\'visualEnabled\', true) ? \'On\' : \'Off\' }}</span></button>' +
              '</div>' +
            '</div>' +
            '<div class="er-drawer" ng-if="showAiMenu">' +
              '<div class="er-row"><span class="er-lbl">Rivals</span>' +
                '<div class="er-step">' +
                  '<button class="er-btn" ng-click="setRivalCount(-1)" ng-disabled="busy || active">-</button>' +
                  '<span class="er-val">{{ rivalCount() === 0 ? \'0 (TT)\' : rivalCount() }}</span>' +
                  '<button class="er-btn" ng-click="setRivalCount(1)" ng-disabled="busy || active">+</button>' +
                '</div></div>' +
              '<div class="er-row"><span class="er-lbl">Opponents</span>' +
                '<button class="er-btn er-cycle" ng-click="cycleOpponentMode()" ng-disabled="busy || active || rivalCount() === 0">{{ opponentModeLabel() }}</button></div>' +
              '<div class="er-grid2">' +
                '<button class="er-btn" ng-click="action(\'watch\')" ng-disabled="busy || !canStart()">Watch AI</button>' +
                '<button class="er-btn er-tog" ng-click="toggleLogRival()" ng-disabled="busy || active"><span>Log #1</span>' +
                  '<span class="er-pill" ng-class="data.logRival ? \'on\' : \'off\'">{{ data.logRival ? \'On\' : \'Off\' }}</span></button>' +
              '</div>' +
              '<div class="er-row"><span class="er-lbl">Rival aggression</span>' +
                '<div class="er-step">' +
                  '<button class="er-btn" ng-click="setAggression(-0.05)" ng-disabled="busy">-</button>' +
                  '<span class="er-val">{{ (data.aggression != null ? data.aggression : 1.0) | number:2 }}</span>' +
                  '<button class="er-btn" ng-click="setAggression(0.05)" ng-disabled="busy">+</button>' +
                '</div></div>' +
              '<div class="er-row"><span class="er-lbl">Straight agg bonus</span>' +
                '<div class="er-step">' +
                  '<button class="er-btn" ng-click="stepParam(\'aggStraightBonus\', -0.05)" ng-disabled="busy">-</button>' +
                  '<span class="er-val">{{ aiParam(\'aggStraightBonus\', 0.35) | number:2 }}</span>' +
                  '<button class="er-btn" ng-click="stepParam(\'aggStraightBonus\', 0.05)" ng-disabled="busy">+</button>' +
                '</div></div>' +
              '<div class="er-grid2">' +
                '<button class="er-btn er-tog" ng-click="toggleAvoidCars()" ng-disabled="busy"><span>Avoid cars</span>' +
                  '<span class="er-pill" ng-class="data.avoidCars !== false ? \'on\' : \'off\'">{{ data.avoidCars !== false ? \'On\' : \'Off\' }}</span></button>' +
                '<button class="er-btn er-tog" ng-click="togglePedalAssist()" ng-disabled="busy"><span>Pedal assist</span>' +
                  '<span class="er-pill" ng-class="data.pedalAssist !== false ? \'on\' : \'off\'">{{ data.pedalAssist !== false ? \'On\' : \'Off\' }}</span></button>' +
                '<button class="er-btn er-tog" ng-click="toggleCustomDriver()" ng-disabled="busy"><span>Custom AI</span>' +
                  '<span class="er-pill" ng-class="data.customDriver !== false ? \'on\' : \'off\'">{{ data.customDriver !== false ? \'On\' : \'Off\' }}</span></button>' +
                '<button class="er-btn er-tog" ng-click="toggleAiParams()" ng-disabled="busy"><span>Skill params</span>' +
                  '<span class="er-pill" ng-class="data.aiParams !== false ? \'on\' : \'off\'">{{ data.aiParams !== false ? \'On\' : \'Off\' }}</span></button>' +
              '</div>' +
              '<button class="er-btn" style="width:100%" ng-class="{active: showAiLab}" ng-click="toggleAiLab()">AI Lab {{ showAiLab ? \'&#9652;\' : \'&#9662;\' }}</button>' +
              '<div class="er-subdrawer" ng-if="showAiLab">' +
                '<div class="er-row"><span class="er-lbl">Debug draw</span>' +
                  '<button class="er-btn er-cycle" ng-click="cycleDebugDraw()" ng-disabled="busy">{{ debugDrawLabel() }}</button></div>' +
                '<div style="display:flex;flex-direction:column;gap:5px" ng-style="data.aiParams === false ? {\'opacity\':0.45} : {}">' +
                  '<div class="er-row"><span class="er-lbl">Turn force</span><div class="er-step">' +
                    '<button class="er-btn" ng-click="stepParam(\'turnForceCoef\', -0.25)" ng-disabled="busy">-</button>' +
                    '<span class="er-val">{{ aiParam(\'turnForceCoef\', 3.5) | number:2 }}</span>' +
                    '<button class="er-btn" ng-click="stepParam(\'turnForceCoef\', 0.25)" ng-disabled="busy">+</button></div></div>' +
                  '<div class="er-row"><span class="er-lbl">Edge dist</span><div class="er-step">' +
                    '<button class="er-btn" ng-click="stepParam(\'edgeDist\', -0.25)" ng-disabled="busy">-</button>' +
                    '<span class="er-val">{{ aiParam(\'edgeDist\', 0.0) | number:2 }}</span>' +
                    '<button class="er-btn" ng-click="stepParam(\'edgeDist\', 0.25)" ng-disabled="busy">+</button></div></div>' +
                  '<div class="er-row"><span class="er-lbl">Look-ahead Kv</span><div class="er-step">' +
                    '<button class="er-btn" ng-click="stepParam(\'lookAheadKv\', -0.05)" ng-disabled="busy">-</button>' +
                    '<span class="er-val">{{ aiParam(\'lookAheadKv\', 0.6) | number:2 }}</span>' +
                    '<button class="er-btn" ng-click="stepParam(\'lookAheadKv\', 0.05)" ng-disabled="busy">+</button></div></div>' +
                  '<div class="er-row"><span class="er-lbl">Friction mult</span><div class="er-step">' +
                    '<button class="er-btn" ng-click="stepParam(\'staticFrictionCoefMult\', -0.05)" ng-disabled="busy">-</button>' +
                    '<span class="er-val">{{ aiParam(\'staticFrictionCoefMult\', 1.05) | number:2 }}</span>' +
                    '<button class="er-btn" ng-click="stepParam(\'staticFrictionCoefMult\', 0.05)" ng-disabled="busy">+</button></div></div>' +
                  '<div class="er-row"><span class="er-lbl">Awareness</span><div class="er-step">' +
                    '<button class="er-btn" ng-click="stepParam(\'awarenessForceCoef\', -0.05)" ng-disabled="busy">-</button>' +
                    '<span class="er-val">{{ aiParam(\'awarenessForceCoef\', 0.25) | number:2 }}</span>' +
                    '<button class="er-btn" ng-click="stepParam(\'awarenessForceCoef\', 0.05)" ng-disabled="busy">+</button></div></div>' +
                '</div>' +
                '<div class="er-row"><span class="er-lbl">Line margin (m)</span><div class="er-step">' +
                  '<button class="er-btn" ng-click="stepParam(\'lineMargin\', -0.10)" ng-disabled="busy">-</button>' +
                  '<span class="er-val">{{ aiParam(\'lineMargin\', 0.25) | number:2 }}</span>' +
                  '<button class="er-btn" ng-click="stepParam(\'lineMargin\', 0.10)" ng-disabled="busy">+</button></div></div>' +
                '<div ng-if="data.aiTest && data.aiTest.last" style="margin-top:2px;color:#94a3b8;font-size:10px;line-height:1.35">' +
                  'Last AI run ({{ data.aiTest.last.reason }}): {{ data.aiTest.last.avgKmh }} avg / {{ data.aiTest.last.maxKmh }} max km/h &middot; ' +
                  '{{ data.aiTest.last.crashes }} crashes &middot; {{ data.aiTest.last.offRoadS }}s off-road &middot; ' +
                  '{{ (data.aiTest.last.getPathRate * 100) | number:0 }}% getPath' +
                '</div>' +
              '</div>' +
            '</div>' +
          '</div>' +
        '</div>' +
      '</div>',
    replace: true,
    link: function (scope) {
      scope.data = {}
      scope.stages = []
      scope.timer = '00:00.00'
      scope.error = ''
      scope.busy = false
      scope.minimized = false
      scope.stageMenuOpen = false
      scope.showAiMenu = false
      scope.showAiLab = false
      scope.showCodriverMenu = false
      var polling = false
      var revision = 0
      var PARAM_BOUNDS = {
        turnForceCoef: [0, 5],
        edgeDist: [-2, 2],
        awarenessForceCoef: [0, 2],
        lookAheadKv: [0.3, 1.0],
        staticFrictionCoefMult: [0.75, 1.5],
        lineMargin: [0.0, 1.5],
        aggStraightBonus: [0.1, 0.9],
      }
      var DEBUG_MODES = ['off', 'trajectory', 'speeds']
      var OPPONENT_MODES = ['match', 'mirror', 'D', 'C', 'B', 'A', 'S', 'X']
      var VOICES = [
        { id: 'ak', label: 'Alex Kihurani (US)' },
        { id: 'dirtwheel', label: 'dirtwheel (US)' },
        { id: 'rh', label: 'HighDef (UK)' },
      ]
      function time(seconds) {
        var cs = Math.floor(Math.max(0, Number(seconds) || 0) * 100)
        var minutes = Math.floor(cs / 6000)
        var secs = Math.floor(cs / 100) % 60
        var fraction = cs % 100
        function pad(n) { return n < 10 ? '0' + n : String(n) }
        return pad(minutes) + ':' + pad(secs) + '.' + pad(fraction)
      }
      scope.formatTime = time
      scope.formatDelta = function (seconds) { return (seconds < 0 ? '-' : '+') + time(Math.abs(seconds)) }
      scope.formatGap = function (metres) {
        if (metres == null) return '--'
        var m = Math.round(Math.abs(metres))
        return m < 5 ? 'level with you' : m + ' m ' + (metres > 0 ? 'ahead' : 'behind')
      }
      scope.formatSpeed = function (mps) { return mps == null ? '--' : Math.round(Number(mps) * 3.6) + ' km/h' }
      scope.toggleMinimize = function () {
        scope.minimized = !scope.minimized
        if (scope.minimized) scope.stageMenuOpen = false
      }
      scope.statusBadgeText = function () {
        if (scope.data.state === 'running') return 'LIVE'
        if (scope.data.state === 'countdown') return 'T-' + (scope.data.countdown || 0)
        if (scope.data.state === 'teleporting') return 'LOAD'
        if (scope.data.state === 'finished') return scope.data.parMedal ? String(scope.data.parMedal).toUpperCase() : 'DONE'
        return scope.data.routeReady ? 'READY' : 'IDLE'
      }
      scope.statusBadgeClass = function () {
        if (scope.data.state === 'running') return 'live'
        if (scope.data.state === 'countdown') return 'cd'
        if (scope.data.state === 'finished' && scope.data.parMedal) return 'gold'
        if (scope.data.routeReady) return 'ready'
        return ''
      }
      scope.progressPct = function () {
        if (scope.data.state === 'finished') return 100
        if (scope.data.state === 'running' && scope.data.checkpointCount > 0) {
          return Math.max(0, Math.min(100, Math.round((Math.max(0, (scope.data.nextCheckpoint || 1) - 1) / scope.data.checkpointCount) * 100)))
        }
        return 0
      }
      function poll() {
        if (polling || scope.busy) return
        polling = true
        var requestedAt = revision
        bngApi.engineLua('(function() local e = rawget(_G, "earthRally_main") ' +
          'if e then return e.status() end return nil end)()', function (data) {
          polling = false
          scope.$evalAsync(function () {
            if (requestedAt !== revision) return
            if (!data) {
              scope.error = 'Earth Rally extension is not loaded. Enable the mod and restart the game.'
              return
            }
            if (scope.error === 'Earth Rally extension is not loaded. Enable the mod and restart the game.') scope.error = ''
            scope.data = data
            var names = data.stages || []
            if (!Array.isArray(names)) {
              names = Object.keys(names).sort(function (a, b) { return Number(a) - Number(b) }).map(function (key) { return names[key] })
            }
            if (names.length !== scope.stages.length || names.some(function (name, i) { return name !== scope.stages[i].name })) {
              scope.stages = names.map(function (name, i) { return { index: i + 1, name: name } })
            }
            scope.selected = data.selected
            scope.timer = time(data.elapsed)
            scope.active = ['teleporting', 'countdown', 'running'].indexOf(data.state) !== -1
            if (scope.active) scope.stageMenuOpen = false
          })
        })
      }
      scope.displayMessage = function () {
        if (scope.data.gpsMode && !scope.data.held && (scope.data.state === 'idle' || scope.data.state === 'ready')) {
          var msg = scope.data.message || ''
          var isDefault = !msg || msg === 'Plot a route on the map, stop, then press Start.' ||
            msg === 'Waiting for the GPS route. Check the map for errors.'
          if (scope.data.state === 'ready' && scope.data.routeReady) return 'GPS route ready. Stop, then press Start.'
          if (isDefault) return scope.data.routeReady ? 'GPS route ready. Stop, then press Start.' : 'Plot a route on the map, stop, then press Start.'
          return msg
        }
        if (scope.data.state === 'ready' && scope.data.routeReady) return 'GPS route ready. Stop at the start, then press Start.'
        return scope.data.message || ''
      }
      scope.canTeleport = function () {
        return scope.data.canTeleport != null ? !!scope.data.canTeleport : (!scope.data.gpsMode && scope.stages.length > 0)
      }
      scope.canTeleportForward = function () {
        if (!scope.data.routeReady || scope.data.held) return false
        return scope.data.state !== 'teleporting' && scope.data.state !== 'countdown'
      }
      scope.canStart = function () {
        if (!scope.data.routeReady || scope.data.held) return false
        if (scope.data.gpsMode) return scope.data.state === 'idle' || scope.data.state === 'ready' || scope.data.state === 'finished'
        return scope.data.state === 'ready' || scope.data.state === 'finished'
      }
      function call(method, arg) {
        scope.busy = true
        scope.error = ''
        revision += 1
        var suffix = arg === undefined ? '' : String(arg)
        bngApi.engineLua('(function() local e = rawget(_G, "earthRally_main") ' +
          'if not e then return {ok=false, why="Earth Rally is not loaded."} end ' +
          'local ok, why = e.' + method + '(' + suffix + ') return {ok=ok, why=why} end)()', function (result) {
          scope.$evalAsync(function () {
            scope.busy = false
            if (!result || !result.ok) scope.error = (result && result.why) || 'Action failed.'
            poll()
          })
        })
      }
      scope.action = function (method) {
        if (['teleport', 'teleportForward', 'start', 'watch', 'cancel', 'estimatePar'].indexOf(method) !== -1) call(method)
      }
      scope.toggleAiMenu = function () {
        scope.showAiMenu = !scope.showAiMenu
        if (scope.showAiMenu) scope.showCodriverMenu = false
      }
      scope.toggleCodriverMenu = function () {
        scope.showCodriverMenu = !scope.showCodriverMenu
        if (scope.showCodriverMenu) scope.showAiMenu = false
      }
      scope.pacenoteVal = function (key, fallback) {
        var pn = scope.data.pacenotes
        return pn && pn[key] != null ? pn[key] : fallback
      }
      scope.togglePacenotes = function () { call('setPacenotesEnabled', scope.pacenoteVal('enabled', true) ? 'false' : 'true') }
      scope.togglePaceAudio = function () { call('setPacenotesAudio', scope.pacenoteVal('audioEnabled', true) ? 'false' : 'true') }
      scope.togglePaceVisual = function () { call('setPacenotesVisual', scope.pacenoteVal('visualEnabled', true) ? 'false' : 'true') }
      scope.voiceLabel = function () {
        var id = scope.pacenoteVal('voice', 'ak')
        for (var i = 0; i < VOICES.length; i++) if (VOICES[i].id === id) return VOICES[i].label
        return VOICES[0].label
      }
      scope.cycleVoice = function () {
        var id = scope.pacenoteVal('voice', 'ak')
        var idx = 0
        for (var i = 0; i < VOICES.length; i++) if (VOICES[i].id === id) { idx = i; break }
        call('setPacenotesVoice', '"' + VOICES[(idx + 1) % VOICES.length].id + '"')
      }
      scope.styleLabel = function () { return scope.pacenoteVal('style', 'enthusiast') === 'casual' ? 'Casual' : 'Enthusiast (1-6)' }
      scope.toggleStyle = function () { call('setPacenotesStyle', '"' + (scope.pacenoteVal('style', 'enthusiast') === 'casual' ? 'enthusiast' : 'casual') + '"') }
      scope.stepLeadTime = function (step) {
        var next = Math.round((Number(scope.pacenoteVal('leadTime', 3.5)) + step) * 100) / 100
        if (isFinite(next)) call('setPacenotesLeadTime', Math.max(1.5, Math.min(6.0, next)))
      }
      scope.rivalCount = function () { return scope.data.rivalCount != null ? Number(scope.data.rivalCount) : 0 }
      scope.setRivalCount = function (step) {
        var next = Math.max(0, Math.min(5, Math.floor(scope.rivalCount() + step)))
        if (isFinite(next)) call('setRivalCount', next)
      }
      scope.opponentModeLabel = function () {
        var mode = scope.data.opponentMode || 'match'
        return mode === 'match' ? 'Match Class' : (mode === 'mirror' ? 'Mirror Car' : 'Class ' + mode)
      }
      scope.cycleOpponentMode = function () {
        var idx = OPPONENT_MODES.indexOf(scope.data.opponentMode || 'match')
        call('setOpponentMode', '"' + OPPONENT_MODES[(idx + 1) % OPPONENT_MODES.length] + '"')
      }
      scope.setAggression = function (step) {
        var cur = scope.data.aggression != null ? Number(scope.data.aggression) : 1.0
        var next = Math.round((cur + step) * 100) / 100
        if (isFinite(next)) call('setAggression', Math.max(0.3, Math.min(2.0, next)))
      }
      scope.toggleAvoidCars = function () { call('setAvoidCars', scope.data.avoidCars === false ? 'true' : 'false') }
      scope.toggleAiParams = function () { call('setAiParams', scope.data.aiParams === false ? 'true' : 'false') }
      scope.togglePedalAssist = function () { call('setPedalAssist', scope.data.pedalAssist === false ? 'true' : 'false') }
      scope.toggleCustomDriver = function () { call('setCustomDriver', scope.data.customDriver === false ? 'true' : 'false') }
      scope.toggleLogRival = function () { call('setLogRival', scope.data.logRival ? 'false' : 'true') }
      scope.toggleAiLab = function () { scope.showAiLab = !scope.showAiLab }
      scope.aiParam = function (name, fallback) {
        var ai = scope.data.ai
        return ai && ai[name] != null ? Number(ai[name]) : fallback
      }
      scope.stepParam = function (name, step) {
        var bounds = PARAM_BOUNDS[name]
        if (!bounds) return
        var next = Math.round((scope.aiParam(name, bounds[0]) + step) * 100) / 100
        if (isFinite(next)) call('setParam', '"' + name + '", ' + Math.max(bounds[0], Math.min(bounds[1], next)))
      }
      scope.debugDrawLabel = function () {
        var mode = scope.data.ai && scope.data.ai.debugDraw || 'off'
        return mode.charAt(0).toUpperCase() + mode.slice(1)
      }
      scope.cycleDebugDraw = function () {
        var idx = DEBUG_MODES.indexOf(scope.data.ai && scope.data.ai.debugDraw || 'off')
        call('setDebugDraw', '"' + DEBUG_MODES[(idx + 1) % DEBUG_MODES.length] + '"')
      }
      scope.gpsStageLabel = function () { return scope.data.gpsName ? ('Current GPS: ' + scope.data.gpsName) : 'Current GPS Route' }
      scope.selectedStageName = function () {
        if (scope.data.gpsMode || scope.selected === 0) return scope.gpsStageLabel()
        var selected = scope.stages[Number(scope.selected) - 1]
        return selected ? selected.name : 'Select a stage'
      }
      scope.toggleStages = function () { if (!scope.busy && !scope.active) scope.stageMenuOpen = !scope.stageMenuOpen }
      scope.selectStage = function (index) {
        var n = Number(index)
        if (!scope.busy && !scope.active && isFinite(n) && Math.floor(n) === n && n >= 0 && n <= scope.stages.length) {
          scope.stageMenuOpen = false
          call('select', n)
        }
      }
      var interval = setInterval(poll, 250)
      poll()
      scope.$on('$destroy', function () { clearInterval(interval) })
    }
  }
}])
