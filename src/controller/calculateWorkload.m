function [W_inst, W_smooth] = calculateWorkload(D_sec, sector_id, varargin)
% CALCULATEWORKLOAD - Calculates instantaneous and smoothed controller workload.
%   Based on 4 key indicators: Volume (N), Vertical movements (V),
%   Conflicts (C), and Handovers (H).
%
%   Syntax
%       [W_inst, W_smooth] = CALCULATEWORKLOAD(D_sec, sector_id)
%       [W_inst, W_smooth] = CALCULATEWORKLOAD(D_sec, sector_id, params)
%       [W_inst, W_smooth] = CALCULATEWORKLOAD(D_sec, sector_id, params, step_idx)
%       [W_inst, W_smooth] = CALCULATEWORKLOAD(D_sec, sector_id, omegas)
%       [W_inst, W_smooth] = CALCULATEWORKLOAD(D_sec, sector_id, omegas, lambda)
%       [W_inst, W_smooth] = CALCULATEWORKLOAD(D_sec, sector_id, omegas, lambda, step_idx)
%
%   Input Arguments
%      * D_sec as struct, traffic currently inside the sector (owned plus
%         buffer traffic for border conflict detection).
%      * sector_id as string/char, unique identifier of the sector (e.g., 'LHCCW1').
%      * params as struct (optional), model parameter struct from defaultErrorParams.
%      * omegas as 1x4 double array (optional), weights for [N, V, C, H].
%         Default is [1, 2, 4, 2].
%      * lambda as double (optional), exponential smoothing factor.
%         Default is 0.7 (overridden by params.tau_mem and params.dt_sec when
%         params struct is provided).
%      * step_idx as double (optional), integer simulation step index used to
%         detect sector reopenings (or run restarts) and reset handover/smoothing
%         history. Default is NaN (no reopen detection).
%
%   Output Arguments
%      * W_inst as double, the instantaneous workload for the current step.
%      * W_smooth as double, the smoothed workload W(t).

    % --- Input Parsing & Defaults ---
    omegas   = [1, 2, 4, 2];
    lambda   = 0.7; % Default smoothing factor (adjustable)
    step_idx = NaN; % Optional simulation step index for reopen detection

    if nargin >= 3 && ~isempty(varargin{1}) && isstruct(varargin{1})
        p = defaultErrorParams(varargin{1});
        omegas = [p.omega_1, p.omega_2, p.omega_3, p.omega_4];
        if p.tau_mem > 0
            dt_min = p.dt_sec / 60;
            lambda = exp(-dt_min / p.tau_mem);
        else
            lambda = 0;
        end
        if nargin >= 4 && ~isempty(varargin{2})
            step_idx = varargin{2};
        end
    else
        if nargin >= 3 && ~isempty(varargin{1})
            omegas = varargin{1};
        end
        if nargin >= 4 && ~isempty(varargin{2})
            lambda = varargin{2};
        end
        if nargin >= 5 && ~isempty(varargin{3})
            step_idx = varargin{3};
        end
    end

    % --- Persistent Memory Initialization ---
    % Map stores the previous state (ICAO24 ids, W_smooth, and step) per sector
    persistent History
    if isempty(History)
        History = containers.Map('KeyType', 'char', 'ValueType', 'any');
    end

    % Ensure sector_id is char for the Map key
    sector_id = char(sector_id);

    % --- Traffic Indicators (N, V, C) ---
    if isempty(D_sec)
        N = 0;
        V = 0;
        C = 0;
        curr_ids = {};
    else
        % Filter strictly owned aircraft for N, V, and sector handover (H) counts
        if isfield(D_sec, 'is_owned')
            owned_mask = arrayfun(@(x) ~isempty(x.is_owned) && ...
                (~isnumeric(x.is_owned) || ~isnan(x.is_owned)) && logical(x.is_owned), D_sec);
            D_owned = D_sec(owned_mask);
        else
            D_owned = D_sec;
        end

        % 1. Volume (N)
        N = length(D_owned);

        % 2. Vertical Movements (V) & unique aircraft IDs (prefer ICAO24 over callsign)
        if N > 0
            V = sum(abs([D_owned.vertical_rate]) > 50);
            if isfield(D_owned, 'ICAO24')
                curr_ids = {D_owned.ICAO24};
            else
                curr_ids = {D_owned.callsign};
            end
            curr_ids = curr_ids(~cellfun('isempty', curr_ids));
        else
            V = 0;
            curr_ids = {};
        end

        % 3. Conflicts (C) - includes owned-owned and owned-foreign border conflicts
        if length(D_sec) > 1
            CM = conflictDetect(D_sec, 5);
            % Count active conflicts only (exclude unapproved Type 3 requests)
            C = sum(CM(:) == 1 | CM(:) == 2) / 2;
        else
            C = 0;
        end
    end

    % --- 4. Handovers (H) using ICAO24; reset history if sector reopened ---
    if isKey(History, sector_id)
        prev_data = History(sector_id);
        is_reopen = ~isnan(step_idx) && isfield(prev_data, 'step') && ...
                    ~isnan(prev_data.step) && ...
                    ((step_idx > prev_data.step + 1) || (step_idx < prev_data.step));
        if is_reopen
            H      = 0;
            W_prev = NaN;
        else
            prev_ids = prev_data.ids;
            % H = Aircraft that ENTERED + Aircraft that LEFT
            entered  = sum(~ismember(curr_ids, prev_ids));
            left     = sum(~ismember(prev_ids, curr_ids));
            H        = entered + left;
            W_prev   = prev_data.W_smooth;
        end
    else
        % First iteration for this sector: no handovers, no previous W
        H      = 0;
        W_prev = NaN;
    end

    % --- Workload Calculation ---
    W_inst = omegas(1)*N + omegas(2)*V + omegas(3)*C + omegas(4)*H;

    if isnan(W_prev)
        W_smooth = W_inst; % First iteration or reopen: W_smooth = W_inst
    else
        W_smooth = lambda * W_prev + (1 - lambda) * W_inst;
    end

    % --- Save current state for the next iteration ---
    History(sector_id) = struct('ids', {curr_ids}, 'W_smooth', W_smooth, 'step', step_idx);
end
