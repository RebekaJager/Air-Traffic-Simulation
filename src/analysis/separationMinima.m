function [n, pairs] = separationMinima(D, horizontal, vertical_ft)

% SEPARATIONMINIMA - Get the number of separation minima infringements in
%   the traffic structure. Separation minima are assumed according to RVSM
%   airspace rules as specified in ICAO Annex 11, as 5 nm horizontally and
%   1000 ft vertically unless otherwise specified by the user.
%
%   A conflict is counted when both horizontal distance < horizontal and
%   vertical distance < vertical_ft hold simultaneously. Horizontal
%   distance uses a fast equirectangular approximation with per-pair
%   midpoint cosine latitude scaling (cos_mid).
%
%   Syntax
%       [n] = SEPARATIONMINIMA(D) Use default values for separation minima
%        (5 nm horizontally, 1000 ft vertically).
%       [n] = SEPARATIONMINIMA(D, horizontal) User-defined horizontal
%        separation minimum with default 1000 ft vertical separation.
%       [n] = SEPARATIONMINIMA(D, horizontal, vertical_ft) User-defined
%        values for both horizontal and vertical separation minima.
%       [n, pairs] = SEPARATIONMINIMA(D, ...) Also return the indices of
%        each infringing aircraft pair.
%
%   Input Arguments
%      * D as struct, structure of traffic data. Uses fields latitude,
%         longitude, and altitude [ft] (falls back to flightlevel * 100 if
%         altitude is absent).
%      * horizontal as double (optional), horizontal separation minimum in
%         nautical miles. Default is 5 nm (also used if empty).
%      * vertical_ft as double (optional), vertical separation minimum in
%         feet. Default is 1000 ft (also used if empty).
%
%   Output Arguments
%      * n as double, the number of unique aircraft experiencing separation
%         minima infringements. E.g. a two-aircraft conflict has the value
%         of 2.
%      * pairs as double (optional), m-by-2 matrix of 1-based row indices
%         [i, j] into D for every infringing aircraft pair, with i < j
%         (no duplicate reversed pairs). Empty 0-by-2 matrix when n == 0.

if nargin < 2 || isempty(horizontal),  horizontal  = 5;    end
if nargin < 3 || isempty(vertical_ft), vertical_ft = 1000; end

num_ac = length(D);
pairs  = zeros(0, 2);
if num_ac < 2
    n = 0;
    return;
end

% Pre-calculate arrays for fast vector operations
lat_rad = deg2rad([D.latitude]);
lon_rad = deg2rad([D.longitude]);
if isfield(D, 'altitude')
    alt = [D.altitude];
else
    alt = [D.flightlevel] * 100;
end

% Vectorized upper-triangle vertical filter before horizontal math (i < j)
[i_idx, j_idx] = find(triu(abs(alt(:) - alt(:)') < vertical_ft, 1));
if isempty(i_idx)
    n = 0;
    return;
end

% Equirectangular distance with per-pair midpoint cosine scaling (no sqrt)
R        = 6371000;
h_sep_m2 = (horizontal * 1852)^2;
cos_mid  = 0.5 * (cos(lat_rad(i_idx)) + cos(lat_rad(j_idx)));
dx       = R .* (lon_rad(i_idx) - lon_rad(j_idx)) .* cos_mid;
dy       = R .* (lat_rad(i_idx) - lat_rad(j_idx));
is_inf   = (dx .* dx + dy .* dy) < h_sep_m2;

pairs          = [i_idx(is_inf), j_idx(is_inf)];
conflict_flags = false(1, num_ac);
if ~isempty(pairs)
    conflict_flags(pairs(:)) = true;
end

% Number of unique aircraft in conflict
n = sum(conflict_flags);
end
