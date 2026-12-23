--- What a loss leaves of a window, by the round trips measured before it.

local Clock = require("cosmic.clock")
local rate = require("cosmic.netstack.rate")

--- An estimate past the first loss, which always halves the window, at
--- the time 0.
local function begun(): rate.Estimate
  local e = rate.new()
  assert(e:after_loss(1000, 0) == 500, "nothing is measured yet")
  return e
end

local function test_a_loss_on_an_empty_path_leaves_what_came()
  local e = begun()
  e:sample(990, Clock.ms(10), Clock.ms(10))
  assert(e:after_loss(1000, Clock.ms(11)) == 990)
  -- Never more than was in flight.
  assert(e:after_loss(900, Clock.ms(11)) == 900)
  -- A little jitter is no queue.
  e = begun()
  e:sample(100, Clock.ms(16), Clock.ms(16))
  e:sample(990, Clock.ms(17), Clock.ms(17))
  assert(e:after_loss(1000, Clock.ms(18)) == 990)
end

local function test_a_loss_at_a_queue_takes_what_waits_in_it()
  local e = begun()
  e:sample(100, Clock.ms(16), Clock.ms(16))
  e:sample(1000, Clock.ms(20), Clock.ms(40))
  assert(e:after_loss(1000, Clock.ms(41)) == 850, "17 ms of 20, a sixteenth for jitter")
  e:sample(1000, Clock.ms(64), Clock.ms(110))
  e:sample(1000, Clock.ms(64), Clock.ms(180))
  assert(e:after_loss(1000, Clock.ms(181)) == 500, "no less than half")
end

--- A link that drops all past its rate, with no queue, shows no longer
--- round trip: what came says what it carries.
local function test_a_loss_at_a_limit_without_a_queue_leaves_the_limit()
  local e = begun()
  e:sample(700, Clock.ms(10), Clock.ms(10))
  assert(e:after_loss(1000, Clock.ms(11)) == 700)
end

--- A round trip measured two before the last says nothing of the path now.
local function test_what_came_is_of_the_last_round_trips()
  local e = begun()
  e:sample(1000, Clock.ms(10), Clock.ms(10))
  e:sample(600, Clock.ms(10), Clock.ms(20))
  assert(e:after_loss(1000, Clock.ms(21)) == 1000)
  e:sample(600, Clock.ms(10), Clock.ms(30))
  assert(e:after_loss(1000, Clock.ms(31)) == 600)
  -- Nor does one from before a quiet spell.
  e:sample(100, Clock.ms(10), Clock.ms(2000))
  assert(e:after_loss(1000, Clock.ms(2001)) == 500)
end

--- A path whose round trip grew for good is measured anew once a loss
--- halves the window, three seconds after the last that did.
local function test_a_loss_every_three_seconds_measures_the_path_anew()
  local e = begun()
  e:sample(1000, Clock.ms(10), Clock.ms(10))
  for at = 100, 2900, 100 do
    e:sample(1000, Clock.ms(40), Clock.ms(at))
  end
  assert(e:after_loss(1000, Clock.ms(2999)) == 500, "a longer path looks like a queue")
  assert(e:after_loss(1000, Clock.ms(3000)) == 500)
  e:sample(1000, Clock.ms(40), Clock.ms(3040))
  assert(e:after_loss(1000, Clock.ms(3041)) == 1000)
end
