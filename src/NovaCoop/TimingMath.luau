--!strict
--[[
	TimingMath (shared)

	The math of a timing interaction, shared so the indicator your client draws and the
	server's judgement agree exactly. A round is a marker moving along a bar from 0 to 1; the
	press is good while the marker is inside the window and perfect near its centre.

		local position = TimingMath.position(round, Workspace:GetServerTimeNow())
		marker.Position = UDim2.fromScale(position, 0.5)

	Motion "PingPong" goes 0 -> 1 -> 0 in one Period; "Loop" goes 0 -> 1 and starts over.
	The round lasts Sweeps periods; pressing never is a miss.
]]

export type Motion = "PingPong" | "Loop"
export type Grade = "Perfect" | "Good" | "Miss"

export type Round = {
	StartAt: number, -- server time the marker leaves 0
	Period: number, -- seconds per sweep
	Motion: Motion,
	WindowCenter: number, -- 0..1
	Window: number, -- width of the good zone, as a fraction of the bar
	Perfect: number, -- width of the perfect zone inside it
	Sweeps: number,
}

local TimingMath = {}

--[=[ Marker position (0..1) at server time `time`. ]=]
function TimingMath.position(round: Round, time: number): number
	local phase = ((time - round.StartAt) / round.Period) % 1
	if round.Motion == "Loop" then
		return phase
	end
	return 1 - math.abs(2 * phase - 1)
end

--[=[
	Grades a marker position: "Perfect" inside the perfect zone, "Good" inside the window,
	otherwise "Miss". Accuracy is 1 at the centre and 0 at the window's edge (and beyond).
]=]
function TimingMath.judge(round: Round, position: number): (Grade, number)
	local distance = math.abs(position - round.WindowCenter)
	local halfWindow = round.Window / 2
	local accuracy = if halfWindow > 0 then math.clamp(1 - distance / halfWindow, 0, 1) else 0
	if distance <= round.Perfect / 2 then
		return "Perfect", accuracy
	elseif distance <= halfWindow then
		return "Good", accuracy
	end
	return "Miss", accuracy
end

--[=[ Server time the round runs out. ]=]
function TimingMath.endsAt(round: Round): number
	return round.StartAt + round.Period * round.Sweeps
end

--[=[ Errors if the timing settings can't make a fair round. ]=]
function TimingMath.validate(round: Round)
	assert(round.Period > 0, "[NovaCoop.Timing] Period must be positive")
	assert(
		round.Motion == "PingPong" or round.Motion == "Loop",
		'[NovaCoop.Timing] Motion must be "PingPong" or "Loop"'
	)
	assert(round.Window > 0 and round.Window <= 1, "[NovaCoop.Timing] Window must be in (0, 1]")
	assert(round.Perfect >= 0 and round.Perfect <= round.Window, "[NovaCoop.Timing] Perfect must be in [0, Window]")
	assert(
		round.WindowCenter - round.Window / 2 >= 0 and round.WindowCenter + round.Window / 2 <= 1,
		"[NovaCoop.Timing] the window must fit on the bar (WindowCenter ± Window/2 within 0..1)"
	)
	assert(round.Sweeps >= 1, "[NovaCoop.Timing] Sweeps must be at least 1")
end

return TimingMath
