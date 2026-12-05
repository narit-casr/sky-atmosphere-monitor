% runHazeTracker.m
%
% STANDALONE SCRIPT. MATLAB R2018b compatible (Linux).
% Called by HazeTrackerTimer (startPlatform, Mondays 07:00). Runs
% haze_season_tracker_SEAsia.m and, if it fails (e.g. NOAA, Open-Meteo or Air4Thai
% timing out):
%   - writes the error to HazeTracker/haze_tracker_errors.txt
%   - tries again 1 hour later, up to 3 times, then waits for next Monday.
% Can also be run by hand:  run('<HazeTracker folder>/runHazeTracker.m')
%
% Note: the tracker starts with "clear", so the folder is set again after it runs.

hzDir = '/media/arun/Seagate Backup Plus Drive/TSRI_ST_71/Activity1_Platform/HazeTracker';
try
    run(fullfile(hzDir, 'haze_season_tracker_SEAsia.m'));
    setappdata(0, 'hazeRetries', 0);
catch hazeErr
    hzDir = '/media/arun/Seagate Backup Plus Drive/TSRI_ST_71/Activity1_Platform/HazeTracker';
    hzN = getappdata(0, 'hazeRetries');
    if isempty(hzN), hzN = 0; end
    fprintf(2, '[%s] Haze tracker failed: %s\n', datestr(now), hazeErr.message);
    hzFid = fopen(fullfile(hzDir, 'haze_tracker_errors.txt'), 'a');
    if hzFid ~= -1
        fprintf(hzFid, '%s | attempt %d | %s\n', datestr(now, 'yyyy-mm-dd HH:MM'), hzN + 1, hazeErr.message);
        fclose(hzFid);
    end
    if hzN < 3
        setappdata(0, 'hazeRetries', hzN + 1);
        % One-shot retry timer; it deletes itself when done
        hzT = timer('Name', 'HazeTrackerRetry', 'StartDelay', 3600, ...
            'TimerFcn', ['run(''' fullfile(hzDir, 'runHazeTracker.m') ''')'], ...
            'StopFcn', @(t, ~) delete(t));
        start(hzT);
        fprintf('  Haze tracker: retry %d of 3 at %s\n', hzN + 1, datestr(now + 1/24, 'HH:MM'));
    else
        setappdata(0, 'hazeRetries', 0);
        fprintf(2, '  Haze tracker: 3 retries failed, next try on Monday.\n');
    end
end
