% processACSMRaw.m
%
% STANDALONE SCRIPT. MATLAB R2018b compatible (Linux).
% TSRI ST 2571, Activity 1 prototype -- background-subtracted organic fragment fractions
% (f43, f44, f60) from the TOF-ACSM raw files (Tofwerk HDF5, YYYYMMDD_HH_MM_SS.h5).
%
% Why: the native exports (processACSM.m) give f43/f44/f60 WITHOUT the filter background
% subtracted, so f44 comes out ~0.4. The raw files keep every 1-s buffer:
%   /PeakData/PeakData   [232 peaks (unit mass, m/z 1-232) x 1 x 40 buffers x nWrites], ions/s
%   /TimingData/BufTimes [40 x nWrites], seconds since the file started
% One 40-s write is saved about every 10 min (one per 10-min sample): 20 one-second buffers
% with the particle filter in (background) + 20 of ambient air
% (checked on TOF136, 1-2 Dec 2026: ambient > filter at m/z 43 in all 105 writes). The order
% is checked again for every file and swapped if needed.
%
% Per hour: d = mean(ambient) - mean(filter) for each m/z (particle signal only; gas-phase
% air, CO2 and instrument background cancel). Organic signal at unit mass (simplified AMS/ACSM
% fragmentation table): org44 = d44, org28 = org44, org18 = 0.225*org44, org17 = 0.25*org18,
% org16 = 0.04*org18, org30 = 0.022*d29; m/z 14, 15, 32, 35-38, 40, 46, 48, 64, 80, 81, 98
% (air, ammonium, nitrate, sulfate, chloride) are left out; other m/z 12-MZ_MAX = d.
%   f43 = d43 / sum(org),  f44 = org44 / sum(org),  f60 = d60 / sum(org)
%
% NOTE: both TOF-ACSMs have capture vaporizers (CV). CV spectra have much higher f44 and lower
% f43 and f60 than the standard vaporizer, so the Ng et al. (2010) triangle does not apply as
% it is, and the f60 background is ~0.0003 instead of ~0.003 (Zheng et al., 2020, AMT 13, 2457).
%
% Each cycle:
%   1. Lists the raw files changed within LIST_MAX_AGE in Teams (rclone lsl).
%   2. Copies those not processed yet (or grown since) one at a time, computes hourly values,
%      deletes the local copy (KEEP_H5 = false; the files stay in Teams).
%   3. Writes/updates <dataDir>/archive/ACSMfrag_<SITE>_YYYYMM.csv:
%      timeLocal (hour beginning), nWrites, orgSig (ions/s), f43, f44, f60
%      processACSM.m reads these and adds them to acsm_obs.json.
%
% RUNS IN THE BACKGROUND (RUN_IN_BACKGROUND = true): every PERIOD_MIN min.
% TO STOP: stopPlatformTimers

clear; clc;
%% ============================ CONFIG =======================================
cfg.rootDir = '/media/arun/Seagate Backup Plus Drive/TSRI_ST_71/Activity1_Platform';
cfg.dataDir = fullfile(cfg.rootDir, 'AerosolChemistry');
cfg.archDir = fullfile(cfg.dataDir, 'archive');
cfg.tmpDir  = fullfile(cfg.dataDir, 'raw_tmp');

% code | Teams folder with the .h5 files (under RCLONE_BASE)
cfg.SITES = {
    'CNX', 'TOF136-CNX/TOF raw data 2026-2027/Acquisition';
    'BKK', 'TOF137-BKK/TOF137-Raw/Acquisition';
    };
cfg.RCLONE_BASE  = 'teams:DataSharing/Data_management/1_Sitestation/2_TOF_ACSM';
cfg.LOCAL_USER   = 'arun';
cfg.LIST_MAX_AGE = '4d';         % raw files changed within this age are checked
cfg.KEEP_H5      = false;        % false: delete the local copy after processing

cfg.CLOCK_UTC_OFFSET_H = 7;      % acquisition PC clock (7 = Thai time), as in processACSM.m
cfg.N_FILTER     = 20;           % buffers per write with the filter in (first half)
cfg.MZ_MAX       = 150;          % organic signal summed over m/z 12..MZ_MAX
cfg.MIN_WRITES_H = 3;            % writes needed for an hourly value (one 40-s write per ~10 min, ~6 per hour)
cfg.EXCL_MZ      = [14 15 32 35 36 37 38 40 46 48 64 80 81 98];

cfg.RUN_IN_BACKGROUND = true;
cfg.PERIOD_MIN = 60;
% ===========================================================================

if ~exist(cfg.archDir, 'dir'), mkdir(cfg.archDir); end
if ~exist(cfg.tmpDir, 'dir'), mkdir(cfg.tmpDir); end
cfg.logFile = fullfile(cfg.dataDir, 'acsm_raw_log.txt');

timerName = 'ACSMRawTimer';
existingTimer = timerfind('Name', timerName);
if ~isempty(existingTimer)
    fprintf('An ACSM raw timer is already running. Stopping and replacing it.\n');
    stop(existingTimer);
    delete(existingTimer);
end

runRawCycleSafe(cfg);

if cfg.RUN_IN_BACKGROUND
    nowLocal = datetime('now');
    nextRun  = dateshift(nowLocal, 'start', 'hour') + hours(1) + minutes(25);
    startDelaySec = max(1, round(seconds(nextRun - nowLocal)));
    rawTimer = timer( ...
        'Name', timerName, ...
        'ExecutionMode', 'fixedRate', ...
        'Period', 60 * cfg.PERIOD_MIN, ...
        'StartDelay', startDelaySec, ...
        'BusyMode', 'drop', ...
        'TimerFcn', @(~,~) runRawCycleSafe(cfg), ...
        'ErrorFcn', @(~,evt) fprintf('ACSM raw timer error: %s\n', evt.Data.message));
    start(rawTimer);
    fprintf('\nACSM raw-file processing is now running in the background.\n');
    fprintf('Every %d min (next run at %s).\n', cfg.PERIOD_MIN, datestr(nextRun, 'HH:MM'));
    fprintf('To stop it, run:  stopPlatformTimers\n\n');
end


%% ============================ LOCAL FUNCTIONS ===============================

function runRawCycleSafe(cfg)
try
    runRawCycle(cfg);
catch ME
    fprintf('[%s] ACSM raw cycle failed: %s\n', datestr(now), ME.message);
    writeLog(cfg.logFile, sprintf('%s | ERROR | %s', datestr(now), ME.message));
end
end


function runRawCycle(cfg)
stateFile = fullfile(cfg.archDir, 'lastState_ACSMraw.mat');
doneKey = {}; doneSize = [];                       % 'SITE/file.h5' and its size when processed
if exist(stateFile, 'file')
    S = load(stateFile);
    doneKey = S.doneKey; doneSize = S.doneSize;
end
[~, who] = system('whoami');
if strcmp(strtrim(who), cfg.LOCAL_USER), as = ''; else, as = ['sudo -u ' cfg.LOCAL_USER ' ']; end
summary = {};

for k = 1:size(cfg.SITES, 1)
    code = cfg.SITES{k, 1};
    src = sprintf('%s/%s', cfg.RCLONE_BASE, cfg.SITES{k, 2});
    [stc, out] = system(sprintf('%srclone lsl "%s" --include "*.h5" --max-depth 1 --max-age %s --timeout 60s 2>&1', ...
        as, src, cfg.LIST_MAX_AGE));
    if stc ~= 0
        writeLog(cfg.logFile, sprintf('%s | ERROR | rclone lsl %s: %s', datestr(now), code, strtrim(out)));
        summary{end+1} = sprintf('%s: list failed', code); %#ok<AGROW>
        continue
    end
    tok = regexp(out, '(\d+)\s+\S+\s+\S+\s+(\d{8}_\d{2}_\d{2}_\d{2}\.h5)', 'tokens');
    nDone = 0;
    for f = 1:numel(tok)
        sz = str2double(tok{f}{1}); fn = tok{f}{2};
        key = [code '/' fn];
        j = find(strcmp(doneKey, key), 1);
        if ~isempty(j) && doneSize(j) == sz, continue; end        % done and unchanged
        loc = fullfile(cfg.tmpDir, fn);
        [stc, out] = system(sprintf('%srclone copyto "%s/%s" "%s" --timeout 120s --retries 2 2>&1', as, src, fn, loc));
        if stc ~= 0
            writeLog(cfg.logFile, sprintf('%s | ERROR | copy %s: %s', datestr(now), key, strtrim(out)));
            continue
        end
        try
            [tH, nW, orgSig, F, msg] = hourlyFractions(loc, fn, cfg);
            if ~isempty(tH), mergeArchive(cfg, code, tH, nW, orgSig, F); end
            writeLog(cfg.logFile, sprintf('%s | %s | %d h %s', datestr(now), key, numel(tH), msg));
            if isempty(j)
                doneKey{end+1, 1} = key; doneSize(end+1, 1) = sz; %#ok<AGROW>
            else
                doneSize(j) = sz;
            end
            nDone = nDone + 1;
        catch ME
            writeLog(cfg.logFile, sprintf('%s | ERROR | %s: %s', datestr(now), key, ME.message));
        end
        if ~cfg.KEEP_H5 && exist(loc, 'file'), delete(loc); end
        save(stateFile, 'doneKey', 'doneSize');
    end
    summary{end+1} = sprintf('%s: %d file(s)', code, nDone); %#ok<AGROW>
end
fprintf('[%s] ACSM raw: %s\n', datestr(now), strjoin(summary, ', '));
end


function [tH, nW, orgSig, F, msg] = hourlyFractions(fn, name, cfg)
% One raw file -> hourly background-subtracted f43, f44, f60 (F = [f43 f44 f60]).
msg = '';
P  = double(h5read(fn, '/PeakData/PeakData'));              % 232 x 1 x 40 x nW
P  = reshape(P, size(P, 1), size(P, 3), size(P, 4));        % m/z x buffer x write
BT = double(h5read(fn, '/TimingData/BufTimes'));            % 40 x nW, s since start
nb = size(P, 2); nf = cfg.N_FILTER;
% Writes with all buffers recorded
ok = squeeze(all(sum(P, 1) > 0, 2));
P = P(:, :, ok); BT = BT(:, ok);
if isempty(P), tH = []; nW = []; orgSig = []; F = []; msg = '(no complete writes)'; return; end
A = squeeze(mean(P(:, nf+1:nb, :), 2));                     % ambient, m/z x write
B = squeeze(mean(P(:, 1:nf, :), 2));                        % filter
if size(A, 1) == 1, A = A'; B = B'; end
% Check the order with m/z 43 (particle signal) relative to m/z 28 (air)
r = median(A(43, :) ./ A(28, :)) / median(B(43, :) ./ B(28, :));
if r < 1, [A, B] = deal(B, A); msg = sprintf('(filter/ambient order swapped, ratio %.2f)', r);
else,     msg = sprintf('(ambient/filter m43 ratio %.2f)', r); end
D = A - B;                                                  % particle signal, m/z x write
% File start time from the name, write mid-times -> Thai local time
t0 = datetime(name(1:17), 'InputFormat', 'yyyyMMdd_HH_mm_ss') + hours(7 - cfg.CLOCK_UTC_OFFSET_H);
tw = t0 + seconds(mean(BT, 1))';
hb = dateshift(tw, 'start', 'hour');
[tH, ~, g] = unique(hb);
nH = numel(tH);
nW = accumarray(g, 1);
orgSig = nan(nH, 1); F = nan(nH, 3);
for h = 1:nH
    if nW(h) < cfg.MIN_WRITES_H, continue; end
    d = mean(D(:, g == h), 2);
    org = d;
    org(44) = d(44); org(28) = org(44); org(18) = 0.225 * org(44);
    org(17) = 0.25 * org(18); org(16) = 0.04 * org(18); org(30) = 0.022 * d(29);
    org(cfg.EXCL_MZ) = 0;
    org(1:11) = 0;
    s = sum(org(12:min(cfg.MZ_MAX, numel(org))));
    if ~(s > 0), continue; end
    orgSig(h) = s;
    F(h, :) = [d(43), org(44), d(60)] / s;
end
keep = ~isnan(orgSig);
tH = tH(keep); nW = nW(keep); orgSig = orgSig(keep); F = F(keep, :);
end


function mergeArchive(cfg, code, tH, nW, orgSig, F)
% Hourly rows into ACSMfrag_<SITE>_YYYYMM.csv; an hour already there is replaced.
ym = year(tH) * 100 + month(tH);
for m = unique(ym)'
    sel = ym == m;
    fn = fullfile(cfg.archDir, sprintf('ACSMfrag_%s_%d.csv', code, m));
    T = tH(sel); X = [nW(sel), orgSig(sel), F(sel, :)];
    if exist(fn, 'file')
        fid = fopen(fn, 'r'); fgetl(fid);
        C = textscan(fid, '%s %f %f %f %f %f', 'Delimiter', ',');
        fclose(fid);
        To = datetime(C{1}, 'InputFormat', 'yyyy-MM-dd HH:mm');
        Xo = [C{2:6}];
        old = ~ismember(To, T);
        T = [To(old); T]; X = [Xo(old, :); X];
    end
    [T, ia] = sort(T); X = X(ia, :);
    fid = fopen(fn, 'w');
    fprintf(fid, 'timeLocal,nWrites,orgSig,f43,f44,f60\n');
    for i = 1:numel(T)
        fprintf(fid, '%s,%d,%.6g,%.5f,%.5f,%.6f\n', datestr(T(i), 'yyyy-mm-dd HH:MM'), X(i, :));
    end
    fclose(fid);
end
end


function writeLog(logFile, msg)
fid = fopen(logFile, 'a');
if fid ~= -1
    fprintf(fid, '%s\n', msg);
    fclose(fid);
end
end
