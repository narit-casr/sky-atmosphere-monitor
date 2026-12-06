% processACSM.m
%
% STANDALONE SCRIPT. MATLAB R2018b compatible (Linux).
% TSRI ST 2571, Activity 1 prototype -- aerosol chemistry from the Aerodyne TOF-ACSMs.
%
% Source: the Acquisition software's daily exports in the NARIT-CASR Teams channel
% (DataSharing/Data_management/1_Sitestation/2_TOF_ACSM/...), copied each cycle with rclone
% (remote "teams", run as user arun) to
%   <dataDir>/BKK/YYYY_MM_DD_ACSM_nativeData.txt   NARIT Bangkok Office (NSTDA), Bangkok (TOF137)
%   <dataDir>/CNX/YYYY_MM_DD_ACSM_nativeData.txt   Princess Sirindhorn AstroPark (TOF136)
% Comma-separated, one row per ~10 min average. Used here:
%   Year, Start_DOY, Stop_DOY  time (fractional day of year, 1.0 = 1 Jan 00:00), taken as the
%                              acquisition PC's clock (local time, see cfg.CLOCK_UTC_OFFSET_H)
%   Status                     0 = normal measurement; other rows are left out
%   Org, SO4, NO3, NH4, Chl    NR-PM1 mass concentrations, ug/m3 (RIE and CE already applied)
%   f43, f44, f60              organic fragment fractions
%   CE                         collection efficiency used by the software
%
% QUALITY CONTROL (each 10-min sample gets a qc code in the archive; only qc = 0 is used):
%   1  rapid sampling: the nearest other sample is < QC_MIN_DUR_MIN away (blank/filter or tuning
%      runs, ~40 s apart; normal data are 10 min apart). Start/Stop in the exports only span the
%      ~37 s acquisition window, so they cannot be used for this.
%   2  calibration signature: NO3 > 3 and Org < 0.5 ug/m3 (NH4NO3 calibration), or total > 3 and
%      Org < 5 % of it ((NH4)2SO4 calibration); ambient air in Thailand never looks like this
%   3  warm-up: the first QC_WARMUP_MIN minutes after a gap longer than QC_GAP_H
%   4  manual: inside a window of cfg.EXCLUDE (e.g. calibrations listed in the Teams folders)
% Short plumes (e.g. fresh smoke, Org > 50) are kept; negative values near zero are kept in the
% hourly means (they are noise around zero) and only clipped at 0 for display.
%
% COLLECTION EFFICIENCY: the concentrations are rescaled to the CE in column 9 of cfg.SITES
% (conc x CE_exported / CE_used). The TOF-ACSMs have capture vaporizers, so CE = 1 (as in the
% CNX paper); the CNX exports use 0.5, which doubled its values. NaN = keep the exported CE.
% The archive keeps the values as exported, so this can be changed at any time.
%
% Each cycle:
%   0. Copies new or changed native files of the last COPY_MAX_AGE from Teams (rclone copy).
%   1. Reads the native files of the last few days, sets the qc codes and appends rows newer than
%      the last saved one to monthly archives: <dataDir>/archive/ACSM_<SITE>_YYYYMM.csv
%      (10-min, as exported, plus dur_min and qc).
%   2. Writes <dashDir>/acsm_obs.json (with f43_bs, f44_bs, f60_bs: background-subtracted
%      hourly fractions from processACSMRaw.m, if available) for the dashboard: hourly means of the last HIST_DAYS days
%      (an hour needs at least MIN_PER_HOUR samples), latest 10-min values and the composition.
%
% RUNS IN THE BACKGROUND (RUN_IN_BACKGROUND = true): every PERIOD_MIN min.
% TO STOP: stopPlatformTimers

clear; clc;
%% ============================ CONFIG =======================================
cfg.rootDir = '/media/arun/Seagate Backup Plus Drive/TSRI_ST_71/Activity1_Platform';
cfg.dataDir = fullfile(cfg.rootDir, 'AerosolChemistry');
cfg.archDir = fullfile(cfg.dataDir, 'archive');
cfg.dashDir = fullfile(cfg.rootDir, 'dashboard', 'dashboard_data');

% code | folder | name | area | lat | lon | instrument | Teams folder (under RCLONE_BASE) | CE used
% BKK: NSTDA office near Victory Monument (Yothi), 13.76 N, 100.54 E as given in the Bangkok
% PM2.5 source-apportionment paper (supplement); replace with the exact rooftop position if known.
cfg.SITES = {
    'CNX', 'CNX', 'Princess Sirindhorn AstroPark', 'Chiang Mai', 18.85320874844, 98.958930881653, ...
        'NARIT (Aerodyne) TOF-ACSM, TOF136', 'TOF136-CNX/TOF raw data 2026-2027/Acquisition', 1;
    'BKK', 'BKK', 'NARIT Bangkok Office (NSTDA)', 'Bangkok', 13.76, 100.54, ...
        'NARIT (Aerodyne) TOF-ACSM, TOF137', 'TOF137-BKK/TOF137-Raw/Acquisition', 1;
    };

% Periods to leave out by hand (site | from | to, local time | reason), e.g. calibrations
cfg.EXCLUDE = {
    'CNX', '2026-11-30 00:00', '2026-12-01 18:30', 'blank and NH4NO3 calibration';
    };

% Copy from Teams with rclone ('' = skip; the files are put in the site folders some other way)
cfg.RCLONE_BASE  = 'teams:DataSharing/Data_management/1_Sitestation/2_TOF_ACSM';
cfg.LOCAL_USER   = 'arun';         % rclone's Microsoft login lives in arun's home
cfg.COPY_MAX_AGE = '4d';           % only files changed within this age are checked

cfg.SPECIES  = {'Org', 'SO4', 'NO3', 'NH4', 'Chl'};
cfg.EXTRA    = {'f43', 'f44', 'f60', 'CE'};
cfg.CLOCK_UTC_OFFSET_H = 7;    % offset of the instruments' clock from UTC (7 = Thai time; 0 if UTC)
cfg.READ_DAYS    = 3;          % native files of the last READ_DAYS days are read each cycle
cfg.HIST_DAYS    = 14;         % hourly history in acsm_obs.json
cfg.MIN_PER_HOUR = 3;          % 10-min samples needed for an hourly mean
cfg.RANGE        = [-2 500];   % ug/m3; a sample with any species outside is left out
cfg.STALE_H      = 6;          % "latest" values older than this are reported as missing
cfg.QC_MIN_DUR_MIN = 5;        % samples closer than this to their neighbours are left out (qc 1)
cfg.QC_GAP_H       = 2;        % a gap longer than this ...
cfg.QC_WARMUP_MIN  = 20;       % ... leaves out this many minutes after it (qc 3)

cfg.RUN_IN_BACKGROUND = true;
cfg.PERIOD_MIN = 10;
% ===========================================================================

if ~exist(cfg.archDir, 'dir'), mkdir(cfg.archDir); end
cfg.logFile = fullfile(cfg.dataDir, 'acsm_log.txt');

timerName = 'ACSMTimer';
existingTimer = timerfind('Name', timerName);
if ~isempty(existingTimer)
    fprintf('An ACSM timer is already running. Stopping and replacing it.\n');
    stop(existingTimer);
    delete(existingTimer);
end

runACSMCycleSafe(cfg);

if cfg.RUN_IN_BACKGROUND
    nowLocal = datetime('now');
    nextRun  = dateshift(nowLocal, 'start', 'minute');
    nextRun  = nextRun + minutes(cfg.PERIOD_MIN - mod(minute(nextRun), cfg.PERIOD_MIN)) + seconds(50);
    startDelaySec = max(1, round(seconds(nextRun - nowLocal)));
    acsmTimer = timer( ...
        'Name', timerName, ...
        'ExecutionMode', 'fixedRate', ...
        'Period', 60 * cfg.PERIOD_MIN, ...
        'StartDelay', startDelaySec, ...
        'BusyMode', 'drop', ...
        'TimerFcn', @(~,~) runACSMCycleSafe(cfg), ...
        'ErrorFcn', @(~,evt) fprintf('ACSM timer error: %s\n', evt.Data.message));
    start(acsmTimer);
    fprintf('\nACSM processing is now running in the background.\n');
    fprintf('Every %d min (next run in %.0f seconds).\n', cfg.PERIOD_MIN, startDelaySec);
    fprintf('To stop it, run:  stopPlatformTimers\n\n');
end


%% ============================ LOCAL FUNCTIONS ===============================

function runACSMCycleSafe(cfg)
try
    runACSMCycle(cfg);
catch ME
    fprintf('[%s] ACSM cycle failed: %s\n', datestr(now), ME.message);
    writeLog(cfg.logFile, sprintf('%s | ERROR | %s', datestr(now), ME.message));
end
end


function runACSMCycle(cfg)
stateFile = fullfile(cfg.archDir, 'lastState_ACSM.mat');
lastCodes = {}; lastT = NaT(0, 1);
if exist(stateFile, 'file')
    S = load(stateFile);
    if isfield(S, 'lastCodes'), lastCodes = S.lastCodes; lastT = S.lastT; end
end
cols = [cfg.SPECIES, cfg.EXTRA, {'dur_min', 'qc'}];
iDur = numel(cols) - 1; iQC = numel(cols);
summary = {};

%% 0. Copy the native files from Teams
if ~isempty(cfg.RCLONE_BASE)
    [~, who] = system('whoami');
    if strcmp(strtrim(who), cfg.LOCAL_USER), as = ''; else, as = ['sudo -u ' cfg.LOCAL_USER ' ']; end
    for k = 1:size(cfg.SITES, 1)
        dst = fullfile(cfg.dataDir, cfg.SITES{k, 2});
        if ~exist(dst, 'dir'), mkdir(dst); end
        cmd = sprintf(['%srclone copy "%s/%s" "%s" --include "*_ACSM_nativeData.txt" --max-depth 1 ' ...
                       '--max-age %s --timeout 60s --retries 2 2>&1'], ...
            as, cfg.RCLONE_BASE, cfg.SITES{k, 8}, dst, cfg.COPY_MAX_AGE);
        [stc, out] = system(cmd);
        if stc ~= 0
            msg = strtrim(out); if numel(msg) > 300, msg = msg(end-299:end); end
            fprintf('[%s] rclone %s failed: %s\n', datestr(now), cfg.SITES{k, 1}, msg);
            writeLog(cfg.logFile, sprintf('%s | ERROR | rclone %s: %s', datestr(now), cfg.SITES{k, 1}, msg));
        end
    end
end

%% 1. Native files -> monthly archives
for k = 1:size(cfg.SITES, 1)
    code = cfg.SITES{k, 1};
    srcDir = fullfile(cfg.dataDir, cfg.SITES{k, 2});
    files = dir(fullfile(srcDir, '*_ACSM_nativeData.txt'));
    if isempty(files), summary{end+1} = sprintf('%s: no files', code); continue; end %#ok<AGROW>
    fd = NaT(numel(files), 1);
    for f = 1:numel(files)
        tok = regexp(files(f).name, '^(\d{4})_(\d{2})_(\d{2})_', 'tokens', 'once');
        if ~isempty(tok), fd(f) = datetime(str2double(tok{1}), str2double(tok{2}), str2double(tok{3})); end
    end
    j = find(strcmp(lastCodes, code), 1);
    if isempty(j)
        use = ~isnat(fd);                                  % first run: everything there is
    else
        use = ~isnat(fd) & fd >= dateshift(datetime('now'), 'start', 'day') - days(cfg.READ_DAYS);
    end
    T = []; V = [];
    for f = find(use)'
        [t, v] = readNative(fullfile(srcDir, files(f).name), cols, cfg);
        T = [T; t]; V = [V; v]; %#ok<AGROW>
    end
    if isempty(T), summary{end+1} = sprintf('%s: +0', code); continue; end %#ok<AGROW>
    [T, ia] = unique(T); V = V(ia, :);
    V(:, iQC) = qcFlags(T, V, cfg, code);
    if ~isempty(j), isNew = T > lastT(j); else, isNew = true(size(T)); end
    if any(isNew)
        appendArchive(cfg, code, T(isNew), V(isNew, :), cols);
        if isempty(j)
            lastCodes{end+1, 1} = code; lastT(end+1, 1) = max(T); %#ok<AGROW>
        else
            lastT(j) = max(T);
        end
    end
    summary{end+1} = sprintf('%s: +%d (%d flagged)', code, sum(isNew), sum(V(isNew, iQC) > 0)); %#ok<AGROW>
end
save(stateFile, 'lastCodes', 'lastT');

%% 2. Archives -> acsm_obs.json
nowL = datetime('now');
t0 = dateshift(nowL, 'start', 'hour') - days(cfg.HIST_DAYS);
tH = (t0:hours(1):dateshift(nowL, 'start', 'hour'))';
nH = numel(tH);
J = struct();
J.generated_local = datestr(nowL, 'yyyy-mm-dd HH:MM');
J.t0_local = datestr(t0, 'yyyy-mm-dd HH:MM');
J.step_h = 1;
J.n = nH;
J.units = 'ug/m3 (NR-PM1); f43, f44, f60 fractions of organic signal';
J.credit = 'NARIT (Aerodyne) TOF-ACSM';
J.qc = sprintf(['samples left out: averaging < %g min (blank/filter runs), calibration signature, ' ...
    'first %g min after gaps > %g h, manual windows'], cfg.QC_MIN_DUR_MIN, cfg.QC_WARMUP_MIN, cfg.QC_GAP_H);
outCols = [cfg.SPECIES, cfg.EXTRA];
J.species = cfg.SPECIES;
st = cell(size(cfg.SITES, 1), 1);
for k = 1:size(cfg.SITES, 1)
    code = cfg.SITES{k, 1};
    [T, V] = readArchive(cfg, code, t0, cols);
    r = struct('id', ['ACSM_' code], 'code', code, 'name', cfg.SITES{k, 3}, 'area', cfg.SITES{k, 4}, ...
               'lat', cfg.SITES{k, 5}, 'lon', cfg.SITES{k, 6}, 'instrument', cfg.SITES{k, 7});
    % QC: keep qc = 0 (archives without a qc column count as 0), count what was left out
    q = V(:, iQC); q(isnan(q)) = 0;
    r.qc_removed = struct('short', sum(q == 1), 'calibration', sum(q == 2), 'warmup', sum(q == 3), ...
                          'manual', sum(q == 4), 'kept', sum(q == 0));
    T = T(q == 0); V = V(q == 0, :);
    % Collection efficiency: conc x CE_exported / CE_used
    ceUse = cfg.SITES{k, 9};
    iCE = find(strcmp(cols, 'CE'), 1);
    if isfinite(ceUse) && ~isempty(V)
        f = V(:, iCE) / ceUse; f(~isfinite(f) | f <= 0) = 1;
        V(:, 1:numel(cfg.SPECIES)) = V(:, 1:numel(cfg.SPECIES)) .* f;
        V(:, iCE) = ceUse;
    end
    r.ce_used = ceUse;
    % Hourly means (sample midpoints, hour-beginning labels)
    H = nan(nH, numel(outCols));
    if ~isempty(T)
        b = floor(hours(T - t0)) + 1;
        ok = b >= 1 & b <= nH;
        for c = 1:numel(outCols)
            x = V(ok, c); bb = b(ok); g = isfinite(x);
            s = accumarray(bb(g), x(g), [nH 1], @sum, NaN);
            m = accumarray(bb(g), 1, [nH 1]);
            h = s ./ m; h(m < cfg.MIN_PER_HOUR) = NaN;
            H(:, c) = h;
        end
    end
    for c = 1:numel(outCols)
        d = 2; if outCols{c}(1) == 'f', d = 3; end
        r.(outCols{c}) = round(H(:, c)', d);
    end
    tot = sum(H(:, 1:numel(cfg.SPECIES)), 2);           % NaN if any species is missing
    r.NRPM1 = round(tot', 2);
    % Background-subtracted f43, f44, f60 from the raw files (processACSMRaw.m), only for
    % hours with quality-checked organics >= 1 ug/m3 (drops calibration and blank hours)
    Fb = readFragArchive(cfg, code, tH);
    Fb(~(H(:, 1) >= 1), :) = NaN;
    r.f43_bs = round(Fb(:, 1)', 4); r.f44_bs = round(Fb(:, 2)', 4); r.f60_bs = round(Fb(:, 3)', 5);
    % Latest 10-min sample
    r.last_local = '';
    r.last = struct();
    if ~isempty(T) && hours(nowL - T(end)) <= cfg.STALE_H
        r.last_local = datestr(T(end), 'yyyy-mm-dd HH:MM');
        for c = 1:numel(outCols), r.last.(outCols{c}) = round(V(end, c), 3); end
        r.last.NRPM1 = round(sum(V(end, 1:numel(cfg.SPECIES))), 2);
    elseif ~isempty(T)
        r.last_local = datestr(T(end), 'yyyy-mm-dd HH:MM');   % shown as "last data", values left out
    end
    st{k} = r;
end
J.sites = [st{:}];
outFile = fullfile(cfg.dashDir, 'acsm_obs.json');
tmp = [outFile '.tmp'];
fid = fopen(tmp, 'w', 'n', 'UTF-8');
fprintf(fid, '%s', jsonencode(J));
fclose(fid);
movefile(tmp, outFile, 'f');

writeLog(cfg.logFile, sprintf('%s | %s', datestr(now), strjoin(summary, ' | ')));
fprintf('[%s] ACSM: %s; acsm_obs.json written (%d h).\n', datestr(now), strjoin(summary, ', '), nH);
end


function [t, v] = readNative(fn, cols, cfg)
% One native export -> sample midpoint times (local) and the columns asked for.
% Rows with Status ~= 0, a bad time, -9999 or a species out of cfg.RANGE are left out.
t = NaT(0, 1); v = zeros(0, numel(cols));
fid = fopen(fn, 'r');
if fid == -1, return; end
hdr = fgetl(fid);
if ~ischar(hdr), fclose(fid); return; end
names = strtrim(strsplit(hdr, ','));
C = textscan(fid, repmat('%f', 1, numel(names)), 'Delimiter', ',', 'CollectOutput', true, ...
             'EmptyValue', NaN, 'ReturnOnError', true);
fclose(fid);
D = C{1};
if isempty(D), return; end
col = @(n) find(strcmp(names, n), 1);
iY = col('Year'); iA = col('Start_DOY'); iB = col('Stop_DOY'); iS = col('Status');
if isempty(iY) || isempty(iA) || isempty(iB), return; end
mid = (D(:, iA) + D(:, iB)) / 2;
ok = isfinite(D(:, iY)) & isfinite(mid) & D(:, iY) > 2000;
if ~isempty(iS), ok = ok & D(:, iS) == 0; end
D = D(ok, :); mid = mid(ok);
t = datetime(D(:, iY), 1, 1) + days(mid - 1) + hours(7 - cfg.CLOCK_UTC_OFFSET_H);   % -> Thai local time
t = dateshift(t, 'start', 'second');
v = nan(size(D, 1), numel(cols));
for c = 1:numel(cols)
    i = col(cols{c});
    if ~isempty(i), v(:, c) = D(:, i); end
end
v(v <= -9998) = NaN;
v(:, strcmp(cols, 'dur_min')) = (D(:, iB) - D(:, iA)) * 1440;
v(:, strcmp(cols, 'qc')) = 0;
nSp = numel(cfg.SPECIES);
bad = any(v(:, 1:nSp) < cfg.RANGE(1) | v(:, 1:nSp) > cfg.RANGE(2), 2);
t = t(~bad); v = v(~bad, :);
end


function q = qcFlags(T, V, cfg, code)
% qc code per sample (0 = good; see the header). T sorted, V columns = [SPECIES, EXTRA, dur, qc].
nSp = numel(cfg.SPECIES);
iOrg = find(strcmp(cfg.SPECIES, 'Org'), 1); iNO3 = find(strcmp(cfg.SPECIES, 'NO3'), 1);
% spacing to the nearest other sample, minutes
dt = minutes(diff(T));
sp = min([Inf; dt], [dt; Inf]);
tot = sum(max(V(:, 1:nSp), 0), 2, 'omitnan');
org = V(:, iOrg); no3 = V(:, iNO3);
q = zeros(numel(T), 1);
% 4 manual windows
for e = 1:size(cfg.EXCLUDE, 1)
    if ~strcmp(cfg.EXCLUDE{e, 1}, code), continue; end
    a = datetime(cfg.EXCLUDE{e, 2}, 'InputFormat', 'yyyy-MM-dd HH:mm');
    b = datetime(cfg.EXCLUDE{e, 3}, 'InputFormat', 'yyyy-MM-dd HH:mm');
    q(T >= a & T <= b) = 4;
end
% 3 warm-up after gaps
g = find(diff(T) > hours(cfg.QC_GAP_H)) + 1;
for i = g'
    q(q == 0 & T >= T(i) & T < T(i) + minutes(cfg.QC_WARMUP_MIN)) = 3;
end
% 2 calibration signature
cal = (no3 > 3 & org < 0.5) | (tot > 3 & org < 0.05 * tot);
q(q == 0 & cal) = 2;
% 1 short averaging
q(q == 0 & sp < cfg.QC_MIN_DUR_MIN) = 1;
end


function F = readFragArchive(cfg, code, tH)
% Hourly [f43 f44 f60] from ACSMfrag_<SITE>_YYYYMM.csv on the hours tH (NaN where missing).
F = nan(numel(tH), 3);
months = unique(dateshift(tH, 'start', 'month'));
for m = 1:numel(months)
    fn = fullfile(cfg.archDir, sprintf('ACSMfrag_%s_%d.csv', code, year(months(m)) * 100 + month(months(m))));
    if ~exist(fn, 'file'), continue; end
    fid = fopen(fn, 'r'); fgetl(fid);
    C = textscan(fid, '%s %f %f %f %f %f', 'Delimiter', ',');
    fclose(fid);
    t = datetime(C{1}, 'InputFormat', 'yyyy-MM-dd HH:mm');
    [tf, loc] = ismember(t, tH);
    F(loc(tf), :) = [C{4}(tf), C{5}(tf), C{6}(tf)];
end
end


function appendArchive(cfg, code, t, V, cols)
ym = year(t) * 100 + month(t);
for m = unique(ym)'
    sel = find(ym == m);
    fn = fullfile(cfg.archDir, sprintf('ACSM_%s_%d.csv', code, m));
    newFile = ~exist(fn, 'file');
    fid = fopen(fn, 'a', 'n', 'UTF-8');
    if newFile, fprintf(fid, 'timeLocal,%s\n', strjoin(cols, ',')); end
    for i = sel'
        fprintf(fid, '%s,%s\n', datestr(t(i), 'yyyy-mm-dd HH:MM:SS'), ...
            strjoin(arrayfun(@(x) numStr(x), V(i, :), 'UniformOutput', false), ','));
    end
    fclose(fid);
end
end


function [T, V] = readArchive(cfg, code, t0, cols)
T = NaT(0, 1); V = zeros(0, numel(cols));
months = unique(dateshift([t0; datetime('now')], 'start', 'month'));
months = (months(1):calmonths(1):months(end))';
for m = 1:numel(months)
    fn = fullfile(cfg.archDir, sprintf('ACSM_%s_%d.csv', code, year(months(m)) * 100 + month(months(m))));
    if ~exist(fn, 'file'), continue; end
    fid = fopen(fn, 'r');
    hdr = strtrim(strsplit(fgetl(fid), ','));
    C = textscan(fid, ['%s' repmat('%f', 1, numel(hdr) - 1)], 'Delimiter', ',', 'EmptyValue', NaN);
    fclose(fid);
    t = datetime(C{1}, 'InputFormat', 'yyyy-MM-dd HH:mm:ss');
    v = nan(numel(t), numel(cols));
    for c = 1:numel(cols)
        i = find(strcmp(hdr, cols{c}), 1);
        if ~isempty(i), v(:, c) = C{i}; end
    end
    T = [T; t]; V = [V; v]; %#ok<AGROW>
end
keep = ~isnat(T) & T >= t0;
T = T(keep); V = V(keep, :);
[T, ia] = unique(T); V = V(ia, :);
end


function s = numStr(x)
if isnan(x), s = 'NaN'; else, s = sprintf('%.4g', x); end
end


function writeLog(logFile, msg)
fid = fopen(logFile, 'a');
if fid ~= -1
    fprintf(fid, '%s\n', msg);
    fclose(fid);
end
end
