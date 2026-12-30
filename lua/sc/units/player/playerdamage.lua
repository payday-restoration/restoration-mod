local mvec1 = Vector3()
local is_pro = Global.game_settings and Global.game_settings.one_down
PlayerDamage._UPPERS_COOLDOWN = tweak_data.upgrades.values.first_aid_kit.uppers_cooldown

Hooks:OverrideFunction(PlayerDamage, "init", function (self, unit)
	self._lives_init = tweak_data.player.damage.LIVES_INIT
	--No longer check for one_down.
	self._lives_init = managers.modifiers:modify_value("PlayerDamage:GetMaximumLives", self._lives_init)
	self._unit = unit
	self._max_health_reduction = managers.player:upgrade_value("player", "max_health_reduction", 1)
	self._healing_reduction = managers.player:upgrade_value("player", "healing_reduction", 1) -- Hijacked to also use as healing increase,from Biker
	self._revives = Application:digest_value(0, true)
	self._uppers_elapsed = 0

	--Unique resmod stuff, needs to be declared earlier.
	self._temp_health = 0 --Hitman temporary health.
	self._health_without_temp = 0 --Health below temp hp. Needed for correct max health calculations.
	self._next_temp_health_decay_t = 0 --When to hit hitman temp health with decay next.
	self._leech_stored_armor = 0 -- Used to store the Leech's armour while they are using the ampoule.
	self:replenish() --Sets a number of things, mostly resetting armor, health, and ui stuff. Vanilla code.
	self._biker_damage_taken = 0 -- Keeps tracks of amount of damage taken for Biker's Cohesion loss.

	local player_manager = managers.player
	self._bleed_out_health = Application:digest_value(tweak_data.player.damage.BLEED_OUT_HEALTH_INIT * player_manager:upgrade_value("player", "bleed_out_health_multiplier", 1), true)
	Global.god_mode = false
	self._god_mode = Global.god_mode
	self._invulnerable = false
	self._mission_damage_blockers = {}
	self._gui = Overlay:newgui()
	self._ws = self._gui:create_screen_workspace()
	self._focus_delay_mul = 1
	self._dmg_interval = tweak_data.player.damage.MIN_DAMAGE_INTERVAL

	if managers.menu:get_controller():get_default_controller_id() ~= "keyboard" and not _G.IS_VR then
		self._dmg_interval = self._dmg_interval * tweak_data.player.controller_damage_grace_multiplier or 2
	end
	
	--change grace period in cs
	self._dmg_interval = managers.modifiers:modify_value("PlayerDamage:CheckingGrace", self._dmg_interval)

	self._next_allowed_dmg_t = Application:digest_value(-100, true)
	self._last_received_dmg = 0 --Last bit of damage received prior to DR effects.
	self._next_allowed_sup_t = -100
	self._last_received_sup = 0
	self._supperssion_data = {}
	self._inflict_damage_body = self._unit:body("inflict_reciever")

	self._inflict_damage_body:set_extension(self._inflict_damage_body:extension() or {})

	local body_ext = PlayerBodyDamage:new(self._unit, self, self._inflict_damage_body)
	self._inflict_damage_body:extension().damage = body_ext

	managers.sequence:add_inflict_updator_body("fire", self._unit:key(), self._inflict_damage_body:key(), self._inflict_damage_body:extension().damage)

	--Load alternate heal over time tweakdata if player is using Sicario or Rogue.
	if player_manager:has_category_upgrade("player", "melee_stacking_heal") then
		self._hot_type = "sicario"
		self._doh_data = tweak_data.upgrades.melee_to_hot_data or {}
		self._hot_amount = managers.player:upgrade_value("player", "heal_over_time", 0)
	elseif player_manager:has_category_upgrade("player", "dodge_stacking_heal") then
		self._hot_type = "rogue"
		self._doh_data = tweak_data.upgrades.dodge_to_hot_data or {}
		self._hot_amount = managers.player:upgrade_value("player", "heal_over_time", 0)
	else 
		self._hot_type = "grinder"
		self._doh_data = tweak_data.upgrades.damage_to_hot_data or {}
		self._hot_amount = managers.player:upgrade_value("player", "damage_to_hot", 0)
	end

	self._damage_to_hot_stack = {}
	self._hot_decay_t = nil
	self._hot_next_heal_t = nil
	self._armor_stored_health = 0
	self._can_take_dmg_timer = 0
	self._regen_on_the_side_timer = 0
	self._regen_on_the_side = false
	self._interaction = managers.interaction
	self._armor_regen_mul = managers.player:upgrade_value("player", "armor_regen_time_mul", 1)
	self._dire_need = managers.player:has_category_upgrade("player", "armor_depleted_stagger_shot")
	self._has_damage_speed = managers.player:has_inactivate_temporary_upgrade("temporary", "damage_speed_multiplier")
	self._has_damage_speed_team = managers.player:upgrade_value("player", "team_damage_speed_multiplier_send", 0) ~= 0
	self._has_mrwi_health_invulnerable = player_manager:has_category_upgrade("temporary", "mrwi_health_invulnerable")
	self._mrwi_last_ricochet_time = 0

	if self._has_mrwi_health_invulnerable then
		local upgrade_values = player_manager:upgrade_value("temporary", "mrwi_health_invulnerable")
		local health_threshold = upgrade_values[1]
		local duration = upgrade_values[2]
		local cooldown = upgrade_values[3]
		self._mrwi_health_invulnerable_threshold = health_threshold
		self._mrwi_health_invulnerable_cooldown = cooldown
	end

	--Unique resmod stuff.
	self._ally_attack = false --Whether or not an ally dealt the last attack. Prevents certain cheese with friendly fire.
	self._dodge_points = 0.0 --The player's dodge stat, gets set by set_dodge_points once players enter their standard state.
	self._dodge_interval = 0.0
	self._dodge_meter = 0.0 --Amount of dodge built up as meter. Caps at '150' dodge.
	self._dodge_meter_prev = 0.0 --dodge in meter from previous frame.
	self._in_smoke_bomb = 0.0 --Sicario tracking stuff; 0 = not in smoke, 1 = inside smoke, 2 = inside own smoke. Tfw no explicit enum support in lua :(
	self._can_survive_one_hit = player_manager:has_category_upgrade("player", "survive_one_hit") --Yakuza ability to survive at 1 hp before going down.
	if self._can_survive_one_hit then
		managers.hud:add_skill("survive_one_hit")
	end
	self._yakuza_bonus_grace = nil
	self._keep_health_on_revive = false --Used for cloaker kicks and taser downs, stops reviving from changing player health.
	self._biker_armor_regen_t = 0.0 --Used to track the time until the next biker armor regen tick.
	self._melee_push_multiplier = 1 - math.min(math.max(player_manager:upgrade_value("player", "resist_melee_push", 0.0) * self:_max_armor(), 0.0), 0.95) --Stun Resistance melee push resist.
	self._max_deflection = (1 - tweak_data.upgrades.max_deflection) - player_manager:upgrade_value("player", "max_deflection_add", 0)
	self._deflection = math.max(1 - player_manager:body_armor_value("deflection", nil, 0) - player_manager:get_deflection_from_skills(), self._max_deflection) --Damage reduction for health. Crashes here mean there is a syntax error in playermanager.
	self._unpierceable = player_manager:has_category_upgrade("player", "unpierceable_armor")
	managers.player:set_damage_absorption("absorption_addend", managers.player:upgrade_value("player", "damage_absorption_addend", 0))

	local bulletproof_aced = managers.player:has_category_upgrade("player", "armor_full_damage_absorb")
	local pm = managers.player
	local base_armor = tweak_data.player.damage.ARMOR_INIT + pm:body_armor_value("armor")
	if bulletproof_aced then
		managers.player:set_damage_absorption("full_armor_absorption", managers.player:upgrade_value("player", "armor_full_damage_absorb", 0)[1] * base_armor)
	end
	self._buildup_meter_hurt_t = 0

	--The rest of this is unchanged vanilla code.
	local function revive_player()
		self:revive(true)
	end

	managers.player:register_message(Message.RevivePlayer, self, revive_player)

	self._current_armor_fill = 0
	local has_swansong_skill = player_manager:has_category_upgrade("temporary", "berserker_damage_multiplier")
	self._current_state = nil
	self._listener_holder = unit:event_listener()

	if player_manager:has_category_upgrade("player", "damage_to_armor") then
		local damage_to_armor_data = player_manager:upgrade_value("player", "damage_to_armor", nil)
		local armor_data = tweak_data.blackmarket.armors[managers.blackmarket:equipped_armor(true, true)]

		if damage_to_armor_data and armor_data then
			local idx = armor_data.upgrade_level
			self._damage_to_armor = {
				armor_value = damage_to_armor_data[idx][1],
				target_tick = damage_to_armor_data[idx][2],
				elapsed = 0
			}

			local function on_damage(damage_info)
				local attacker_unit = damage_info and damage_info.attacker_unit

				if alive(attacker_unit) and attacker_unit:base() and attacker_unit:base().thrower_unit then
					attacker_unit = attacker_unit:base():thrower_unit()
				end

				if self._unit == attacker_unit then
					local time = Application:time()

					if self._damage_to_armor.target_tick < time - self._damage_to_armor.elapsed then
						self._damage_to_armor.elapsed = time

						self:restore_armor(self._damage_to_armor.armor_value, true)
					end
				end
			end

			CopDamage.register_listener("on_damage", {"on_damage"}, on_damage)
		end
	end

	self._listener_holder:add("on_use_armor_bag", {"on_use_armor_bag"}, callback(self, self, "_on_use_armor_bag_event"))

	if self:_init_armor_grinding_data() then

		function self._on_damage_callback_func()
			return callback(self, self, "_on_damage_armor_grinding")
		end

		self:_add_on_damage_event()
		self._listener_holder:add("on_enter_bleedout", {"on_enter_bleedout"}, callback(self, self, "_on_enter_bleedout_event"))

		if has_swansong_skill then
			self._listener_holder:add("on_enter_swansong", {"on_enter_swansong"}, callback(self, self, "_on_enter_swansong_event"))
			self._listener_holder:add("on_exit_swansong", {"on_enter_bleedout"}, callback(self, self, "_on_exit_swansong_event"))
		end

		self._listener_holder:add("on_revive", {"on_revive"}, callback(self, self, "_on_revive_event"))
	else
		self:_init_standard_listeners()
	end

	-- Biker: Back To It, revival with stacks
	if managers.player:has_category_upgrade("player", "biker_stacks_on_revive") then
		self._listener_holder:add("_biker_revive_with_stacks", {
			"on_revive"
		}, callback(self, self, "_on_biker_revive_with_stacks"))
	end

	if player_manager:has_category_upgrade("player", "revive_damage_reduction") and player_manager:has_category_upgrade("player", "revive_damage_reduction") then

		local function on_revive_interaction_start()
			managers.player:set_property("revive_damage_reduction", player_manager:upgrade_value("player", "revive_damage_reduction"), 1)
			managers.hud:remove_skill("revive_damage_reduction")
			managers.hud:add_skill("revive_damage_reduction")
		end

		local function on_exit_interaction()
			managers.player:remove_property("revive_damage_reduction")
			if not managers.player:has_activate_temporary_upgrade("temporary", "revive_damage_reduction") then
				managers.hud:remove_skill("revive_damage_reduction")
			end
		end

		local function on_revive_interaction_success()
			managers.player:activate_temporary_upgrade("temporary", "revive_damage_reduction")
		end

		self._listener_holder:add("on_revive_interaction_start", {"on_revive_interaction_start"}, on_revive_interaction_start)
		self._listener_holder:add("on_revive_interaction_interrupt", {"on_revive_interaction_interrupt"}, on_exit_interaction)
		self._listener_holder:add("on_revive_interaction_success", {"on_revive_interaction_success"}, on_revive_interaction_success)
	end

	managers.mission:add_global_event_listener("player_regenerate_armor", {"player_regenerate_armor"}, callback(self, self, "_regenerate_armor"))
	managers.mission:add_global_event_listener("player_force_bleedout", {"player_force_bleedout"}, callback(self, self, "force_into_bleedout", false))

	local level_tweak = tweak_data.levels[managers.job:current_level_id()]

	if level_tweak and level_tweak.is_safehouse and not level_tweak.is_safehouse_combat then
		self:set_mission_damage_blockers("damage_fall_disabled", true)
		self:set_mission_damage_blockers("invulnerable", true)
	end
	
	self._delayed_damage = {
		epsilon = 0.001,
		chunks = {}
	}

	-- For Stoic's healing method.
	self._delayed_healing = {
		epsilon = 0.001,
		chunks = {}
	}

	self:clear_delayed_damage()
	self:clear_delayed_healing()
	
	self._slowdowns = {}
	self._can_play_tinnitus = not managers.user:get_setting("accessibility_sounds_tinnitus") or false
	self._can_play_tinnitus_clbk_func = callback(self, self, "clbk_tinnitus_toggle_changed")

	managers.user:add_setting_changed_callback("accessibility_sounds_tinnitus", self._can_play_tinnitus_clbk_func)	
end)

--check_ally_attack == check if the attack came from an ally at all.
function PlayerDamage:is_friendly_fire(unit, check_ally_attack, is_explosive)
	if not unit then
		return false
	end

	local movement_ext = alive(unit) and unit.movement and unit:movement() --Deals with funny case with enemy thrown frags.
	if not movement_ext or movement_ext:team() ~= self._unit:movement():team() and movement_ext:friendly_fire() then
		return false
	end

	local friendly_fire = nil

	if not check_ally_attack then --Ignore modifiers is used for the self._ally_attack check to prevent certain cheese strats with friendly fire.
		--Pro jobs enable friendly fire.
		if Global.game_settings and Global.game_settings.one_down and unit:base() and unit:base().is_husk_player then
			friendly_fire = false
		else --Otherwise, check if the mutator or modifier is active.
			friendly_fire = not unit:movement():team().foes[self._unit:movement():team().id] and not is_explosive
			friendly_fire = managers.mutators:modify_value("PlayerDamage:FriendlyFire", friendly_fire)
			friendly_fire = managers.modifiers:modify_value("PlayerDamage:FriendlyFire", friendly_fire)
		end
	else
		friendly_fire = not unit:movement():team().foes[self._unit:movement():team().id]
	end

	return friendly_fire
end

--General function to deal with god mode and stuff. Uses same checks as vanilla damage_bullet().
--Not to be confused with vanilla function using similar name.
function PlayerDamage:can_take_damage(attack_data, damage_info)
	if not self:_chk_can_take_dmg() then
		return false
	elseif self._god_mode then
		if attack_data.damage and attack_data.damage > 0 then
			self:_send_damage_drama(attack_data, attack_data.damage)
		end
		self:_call_listeners(damage_info)
		return false
	elseif self._invulnerable or self._mission_damage_blockers.invulnerable then
		self:_call_listeners(damage_info)
		return false
	elseif self:incapacitated() then
		return false
	elseif self:is_friendly_fire(attack_data.attacker_unit, nil, (attack_data.variant == "fire" or attack_data.variant == "explosion")) then
		return false
	elseif self:_chk_dmg_too_soon(attack_data.damage, attack_data.attacker_unit, ( (not attack_data.is_hit and attack_data.variant == "fire") or attack_data.variant == "explosion")) then
		return false
	elseif self._unit:movement():current_state().immortal then
		return false
	elseif  attack_data.col_ray and self._revive_miss and math.random() < self._revive_miss then
		self:play_whizby(attack_data.col_ray.position)
		return false
	end
	return true
end

function PlayerDamage:_chk_dmg_too_soon(damage, attacker_unit, is_explosive)
	local ignore_check = is_explosive or (attacker_unit and alive(attacker_unit) and attacker_unit == self._unit)
	local next_allowed_dmg_t = type(self._next_allowed_dmg_t) == "number" and self._next_allowed_dmg_t or Application:digest_value(self._next_allowed_dmg_t, false)

	if not ignore_check and (damage <= self._last_received_dmg + 0.01 and managers.player:player_timer():time() < next_allowed_dmg_t) then
		return true
	end
end

--Special function to handle damage dealt to players in bleedout.
function PlayerDamage:_bleed_out_damage(attack_data)
	self._unit:sound():play("player_hit_permadamage")
	local deflection = math.max(self._deflection - (managers.player:upgrade_value("player", "frenzy_deflection", 0) * (1 - self:health_ratio())), self._max_deflection)
	attack_data.damage = attack_data.damage * deflection
	local health_subtracted = Application:digest_value(self._bleed_out_health, false)
	self._bleed_out_health = Application:digest_value(math.max(0, health_subtracted - attack_data.damage), true)
	health_subtracted = health_subtracted - Application:digest_value(self._bleed_out_health, false)

	if Application:digest_value(self._bleed_out_health, false) <= 0 then
		managers.player:set_player_state("fatal")
	end

	if health_subtracted > 0 then
		self:_send_damage_drama(attack_data, health_subtracted)
	end
end

--Generic damage taken function. Returns whether or not damage was actually applied. Is called by the damage_x functions.
function PlayerDamage:_apply_damage(attack_data, damage_info, variant, t)
	--Stop if no damage actually needs to be applied.
	if attack_data.damage <= 0 then
		return false
	end

	--Get hit direction and display it on hud.
	local attacker_unit = attack_data.attacker_unit
	local self_damage = attacker_unit and alive(attacker_unit) and attacker_unit == self._unit

	local pm = managers.player
	if is_pro and self_damage then
		attack_data.damage = attack_data.damage * 2
	end
	
	--Mutators/Modifiers stuff
	attack_data.damage = managers.mutators:modify_value("PlayerDamage:TakeDamageBullet", attack_data.damage)	

	if alive(attacker_unit) then
		self:_hit_direction(attack_data.attacker_unit:position(), attack_data.col_ray and attack_data.col_ray.ray or damage_info.attack_dir)
	end
	
	self._last_received_dmg = math.huge --As opposed to raw damage (attack_data.damage), just an idea to see if the game feels better without grace piercing
	
	local pm = managers.player
	local damage_grace_mult = 1
	if 0 >= self:get_real_armor() and pm:has_category_upgrade("player", "damage_grace_mult") then
		damage_grace_mult = pm:upgrade_value("player", "damage_grace_mult", 1)
	end
	self._next_allowed_dmg_t = Application:digest_value(t + (self._dmg_interval * damage_grace_mult), true)

	--Perform overall damage reduction calcs.
	--NOTE: Stoic damage delay and Deflection are handled in _calc_health_damage()
	attack_data.damage = attack_data.damage * ((not self_damage and pm:damage_reduction_skill_multiplier(variant)) or 1)
	local damage_absorption = pm:damage_absorption()
	if not self_damage and damage_absorption > 0 then
		attack_data.damage = attack_data.damage - damage_absorption
	end

	attack_data.damage = math.max(attack_data.damage, 0.1)
	
	if self._bleed_out then --If player is in bleedout, redirect to the bleedout damage function.
		self:_bleed_out_damage(attack_data)
		
		return false --Return that player was already downed
	end

	--Apply audio que for damage taken.
	if 0 < self:get_real_armor() then
		if variant ~= "melee" then
			self._unit:sound():play("player_hit")
		else
			self._unit:sound():play("melee_hit_body")
		end
	else
		self._unit:sound():play("player_hit_permadamage")
	end
	
	--Leech stuff
	self:copr_update_attack_data(attack_data)	

	self:mutator_update_attack_data(attack_data)

	--Kingpin stuff.
	self._ally_attack = self:is_friendly_fire(attacker_unit, true, variant == "explosion" or variant == "fire") --Filter out friendly fire from perk deck stuff and the armor_broken flag.
	if not self_damage and not self._ally_attack then
		self:_check_chico_heal(attack_data)
	end

	--Notify listeners.
	pm:send_message(Message.OnPlayerDamage, nil, attack_data)
	self:_call_listeners(damage_info)

	--Apply armor damage.
	local armor_reduction_multiplier = 0
	if 0 >= self:get_real_armor() then
		armor_reduction_multiplier = 1
	end
	local health_subtracted = self:_calc_armor_damage(attack_data) --this is intentionally calling the vanilla "_calc_armor_damage" function, you can check the reasoning in "lua/sc/entry.lua"

	--Apply health damage.
	if ((attack_data.armor_piercing or variant == "explosion" or variant == "fire") and not self._unpierceable) or self_damage then
		attack_data.damage = attack_data.damage - health_subtracted
		if not _G.IS_VR then --Add screen effect to signify armor piercing attack.
			local effect_alpha = (restoration.Options:GetValue("HUD/Extra/ScreenEffectAlpha") or 1)
			managers.hud:activate_effect_screen(0.75, Vector3(1, 0.2, 0) * effect_alpha, "armor_piercing")
		end
	else
		attack_data.damage = attack_data.damage * armor_reduction_multiplier
	end
	health_subtracted = health_subtracted + self:_calc_health_damage(attack_data) --this is intentionally calling the vanilla "_calc_health_damage" function, you can check the reasoning in "lua/sc/entry.lua"

	if health_subtracted > 0 then
		self:_send_damage_drama(attack_data, health_subtracted)
	end

	--Unique kill taunt stuff, in case player was knocked into bleedout.
	if self._bleed_out and alive(attacker_unit) and attacker_unit:alive() then
		self:chk_queue_taunt_line(attack_data)
	end

	return true
end


function PlayerDamage:_mrwick_ricochet_bullets(attack_data, armor_break)
	local pm = managers.player
	local hit_chance = pm:upgrade_value("player", "dodge_ricochet_bullets")[1]
	local cooldown = pm:upgrade_value("player", "dodge_ricochet_bullets")[2]
	local armor_break_dmg_mult = pm:upgrade_value("player", "dodge_ricochet_bullets")[3]
	local from = Vector3()
	local to = Vector3()
	local dir = Vector3()
	local t = TimerManager:game():time()
	local attacker_unit = attack_data.attacker_unit

	if attacker_unit and (not armor_break or (armor_break and t > self._mrwi_last_ricochet_time + cooldown)) then
		if armor_break then
			self._mrwi_last_ricochet_time = t
		end
		
		--[[
		if math.rand(1) > hit_chance then
			return
		end
		--]]

		local player_unit = pm:local_player()

		if not attack_data.col_ray or (not alive(attacker_unit) or not attacker_unit:character_damage() or attacker_unit:character_damage():dead() or not attacker_unit:character_damage().damage_simple) then
			return
		end

		if armor_break then
			attack_data.damage = attack_data.damage * armor_break_dmg_mult
		end

		mvector3.set(dir, attack_data.col_ray.ray)
		mvector3.negate(dir)
		mvector3.set(to, attack_data.col_ray.position)
		mvector3.set(from, dir)
		mvector3.multiply(from, attack_data.col_ray.distance or 20000)
		mvector3.add(from, to)
		math.point_on_line(from, to, player_unit:movement():m_head_pos(), to)
		mvector3.direction(dir, to, from)
		mvector3.set(from, to)
		mvector3.set(to, dir)
		mvector3.spread(to, 3)
		mvector3.multiply(to, 20000)
		mvector3.add(to, from)

		local ray_hits = RaycastWeaponBase.collect_hits(from, to, {
			ignore_unit = {
				player_unit
			}
		})
		local hit_dmg_ext = nil

		for _, col_ray in ipairs(ray_hits) do
			hit_dmg_ext = col_ray.unit:character_damage()

			if hit_dmg_ext and hit_dmg_ext.damage_simple then
				hit_dmg_ext:damage_simple({
					variant = "bullet",
					damage = attack_data.damage,
					attacker_unit = player_unit,
					pos = col_ray.position,
					attack_dir = dir
				})
				managers.game_play_central:play_impact_flesh({
					col_ray = col_ray
				})
			end

			managers.game_play_central:play_impact_sound_and_effects({
				col_ray = col_ray
			})
		end

		local furthest_hit = ray_hits[#ray_hits]

		if furthest_hit and furthest_hit.distance > 600 or not furthest_hit then
			local trail_effect_table = {
				effect = RaycastWeaponBase.TRAIL_EFFECT,
				normal = dir,
				position = from
			}
			local trail = World:effect_manager():spawn(trail_effect_table)

			if furthest_hit then
				World:effect_manager():set_remaining_lifetime(trail, math.clamp((furthest_hit.distance - 600) / 10000, 0, furthest_hit.distance))
			end
		end
	end
end

--All damage_x functions have been rewritten.
function PlayerDamage:damage_bullet(attack_data)
	local attacker_unit = attack_data.attacker_unit
	local damage_info = {
		result = {type = "hurt", variant = "bullet"},
		attacker_unit = attacker_unit,
		attack_dir = attack_data.attacker_unit and attack_data.attacker_unit:movement():m_pos() - self._unit:movement():m_pos() or Vector3(1, 0, 0),
		pos = mvector3.copy(self._unit:movement():m_head_pos())
	}

	--Vanilla checks just encased into a function for reuse.
	if not self:can_take_damage(attack_data, damage_info) then
		return
	end

	local pm = managers.player
	local t = pm:player_timer():time()
	local hit_pos = mvector3.copy(self._unit:movement():m_com())
	local attack_dir = nil
	if attacker_unit then
		attack_dir = hit_pos - attacker_unit:position()
		mvector3.normalize(attack_dir)
	else
		attack_dir = self._unit:rotation():y()
	end

	--local armor_dodge_mult = pm:body_armor_value("dodge_grace", nil, 0) or 1
	local grace_bonus = self._dmg_interval + self._dodge_interval
	if self._yakuza_bonus_grace then
		self._yakuza_bonus_grace = nil
		local yakuza_grace_ratio = 2.5 * (1 - self:health_ratio())
		if grace_bonus then
			grace_bonus = math.min(grace_bonus * yakuza_grace_ratio, 0.9)
		else 
			grace_bonus = math.min(self._dmg_interval * yakuza_grace_ratio, 0.9)
		end
	end
	
	if attack_data.damage > 0 then
		self:fill_dodge_meter(self._dodge_points) --Getting attacked fills your dodge meter by your dodge stat.
		local can_dodge = self._dodge_meter >= 1.0 and not managers.player:has_activate_temporary_upgrade("temporary", "copr_ability")

		if alive(attacker_unit) and tweak_data.character[attacker_unit:base()._tweak_table] then
			local driving = self._unit:movement():current_state().driving
			local in_air = self._unit:movement():current_state():in_air()
			local hit_in_air = self._unit:movement():current_state()._hit_in_air
			local on_ladder = self._unit:movement():current_state():on_ladder() 
			local distance = attacker_unit and hit_pos and mvector3.distance(attacker_unit:position(), hit_pos)
			local range = nil

			--Apply slow debuff if bullet has one.
			if tweak_data.character[attacker_unit:base()._tweak_table].slowing_bullets and alive(self._unit) and not driving then
				local slow_data = tweak_data.character[attacker_unit:base()._tweak_table].slowing_bullets
				range = slow_data and slow_data.range 
				if not range or (range and distance < range) then
					if slow_data.taunt then
						attacker_unit:sound():say("post_tasing_taunt")
					end
					managers.player:apply_slow_debuff(slow_data.duration * ((can_dodge and 0.5) or 1), slow_data.power * ((can_dodge and 0.5) or 1), true)
				end
			end

			local knockback_resistance = pm:upgrade_value("player", "knockback_resistance", 1) or 1
			knockback_resistance = knockback_resistance * (1 - math.min(math.max(pm:upgrade_value("player", "resist_knockback_push", 0.0) * self:_max_armor(), 0.0), 0.95))
			--Pain and suffering
			if distance then
				local effect_alpha = (restoration.Options:GetValue("HUD/Extra/ScreenEffectAlpha") or 1)
				--Scab Gunner
				if tweak_data.character[attacker_unit:base()._tweak_table].dt_suppress and alive(self._unit) and not driving then
					range = tweak_data.character[attacker_unit:base()._tweak_table].dt_suppress.range
					if distance < range and not on_ladder and not hit_in_air then
						local attack_vec = attack_dir:with_z(0.1):normalized() * 600
						mvector3.multiply(attack_vec, 0.5 * ((can_dodge and 0.5) or 1) * knockback_resistance)
						self._unit:movement():current_state():push(attack_vec, true, 0.2, true)
						if in_air then
							self._unit:movement():current_state()._hit_in_air = true
						end
					end
					local vars = {
						"melee_hit",
						"melee_hit_var2"
					}
					self._unit:camera():play_shaker(vars[math.random(#vars)], 0.02)
					self._unit:movement():current_state()._spread_stun_t = 0.5
					managers.hud:activate_effect_screen(0.75, Vector3(0.6, 0.3, 0.1) * effect_alpha, "dt_suppress")
				end

				--Shotgunner
				if tweak_data.character[attacker_unit:base()._tweak_table].dt_sgunner and alive(self._unit) and not driving and not can_dodge then
					range = tweak_data.character[attacker_unit:base()._tweak_table].dt_sgunner.range
					local flashbang_mul = managers.player:upgrade_value("player", "flashbang_multiplier")
					local atk_inv = attacker_unit.inventory and attacker_unit:inventory()
					local atk_eq = atk_inv and atk_inv.equipped_unit and atk_inv:equipped_unit()
					local atk_eq_base = atk_eq and atk_eq.base and atk_eq:base()
					local conc_tweak = atk_eq_base and atk_eq_base.concussion_tweak and atk_eq_base:concussion_tweak()
					local conc_mul = (conc_tweak and conc_tweak.mul or tweak_data.character.concussion_multiplier or 1) * flashbang_mul
					local sound_tweak = conc_tweak and conc_tweak.sound_duration
					local sound_eff_mul = (sound_tweak and sound_tweak.mul or 0.3) * flashbang_mul
					if distance < range then
						local vars = {
							"melee_hit",
							"melee_hit_var2"
						}
						self._unit:camera():play_shaker(vars[math.random(#vars)], 0.25, 0.5)
						local d_scope_t = 1.5 * flashbang_mul
						self._unit:movement():current_state()._d_scope_t = d_scope_t
						managers.hud:activate_effect_screen(d_scope_t, Vector3(0.35, 0.25, 0.1) * effect_alpha, "dt_sgunner")
						managers.environment_controller:set_concussion_grenade(self._unit:movement():m_head_pos(), true, 0, 0, conc_mul, true, true)
						self._unit:movement():current_state():_do_aimpunch(attack_dir, flashbang_mul)
						self:on_concussion(sound_eff_mul, false, sound_tweak)
					end
				end

			end
		end

		if can_dodge then --Dodge attacks if your meter is at '100'.
			--This shit needs to be here, it is what it is
			if pm:has_category_upgrade("player", "dodge_ricochet_bullets") then
				self:_mrwick_ricochet_bullets(attack_data)
				pm:register_message(Message.OnPlayerDodge, "dodge_ricochet_bullets", on_player_dodged)
			else
				pm:unregister_message(Message.OnPlayerDodge, "dodge_ricochet_bullets")
			end

			--if 0 < self:get_real_armor() then
				self:_check_chico_heal(attack_data, true)
			--end

			self._unit:sound():play("Play_star_hit")
			if attack_data.damage > 0 then
				local unit_movement = self._unit:movement()
				--[[
				local drain_mult = 0
				if unit_movement then
					local current_state = unit_movement and unit_movement.current_state and unit_movement:current_state()
					local advmov = current_state and (current_state:in_air() or current_state._is_sliding or current_state._is_wallrunning)
					if (unit_movement:running() or advmov) then
						drain_mult = 1
					end
				end
				self._unit:movement():subtract_stamina(8 * drain_mult)
				--]]
				self:fill_dodge_meter(-1.0) --If attack is dodged, subtract '100' from the meter.
				self:_send_damage_drama(attack_data, 0)
				self._next_allowed_dmg_t = Application:digest_value(t + math.max(grace_bonus, self._dmg_interval), true)
			end
			self:_call_listeners(damage_info)
			self:play_whizby(attack_data.col_ray.position)
			self:_hit_direction(attack_data.attacker_unit:position(), attack_data.col_ray and attack_data.col_ray.ray or damage_info.attack_dir)
			self._last_received_dmg = math.huge --Makes the grace period from dodging effectively impossible to pierce.
			if not self:is_friendly_fire(attacker_unit, true) then
				managers.player:send_message(Message.OnPlayerDodge, nil, attack_data) --Call skills that listen for dodging.
			end
			return	
		end
	end

	if attacker_unit:base()._tweak_table == "tank" or attacker_unit:base()._tweak_table == "tank_black" or attacker_unit:base()._tweak_table == "tank_skull" or attacker_unit:base()._tweak_table == "tank_medic" or attacker_unit:base()._tweak_table == "tank_mini" or attacker_unit:base()._tweak_table == "tank_biker" or attacker_unit:base()._tweak_table == "tank_titan" or attacker_unit:base()._tweak_table == "tank_titan_assault" or attacker_unit:base()._tweak_table == "tank_hw" or attacker_unit:base()._tweak_table == "tank_hw_black" then
		managers.achievment:set_script_data("dodge_this_fail", true)
	end
	
	local shake_armor_multiplier = pm:body_armor_value("damage_shake") * pm:upgrade_value("player", "damage_shake_multiplier", 1)
	local gui_shake_number = tweak_data.gui.armor_damage_shake_base / shake_armor_multiplier
	gui_shake_number = gui_shake_number + pm:upgrade_value("player", "damage_shake_addend", 0)
	shake_armor_multiplier = tweak_data.gui.armor_damage_shake_base / gui_shake_number
	local shake_multiplier = math.clamp(attack_data.damage, 0.2, 5) * shake_armor_multiplier
	self._unit:camera():play_shaker("player_land", 0.3 * shake_multiplier)
	self._unit:camera():play_shaker("player_bullet_damage", 1 * shake_multiplier)
	managers.rumble:play("damage_bullet")
	
	if not self:_apply_damage(attack_data, damage_info, "bullet", t) then
		return
	end

	local attack_dir = nil
	if attacker_unit then
		attack_dir = hit_pos - attacker_unit:position()
		mvector3.normalize(attack_dir)
	else
		attack_dir = self._unit:rotation():y()
	end

	managers.game_play_central:sync_play_impact_flesh(hit_pos, attack_dir)
	
	return 
end

function PlayerDamage:damage_fire_hit(attack_data)
	local attacker_unit = attack_data.attacker_unit
	local damage_info = {
		result = {type = "hurt", variant = "fire"},
		attacker_unit = attacker_unit
	}

	--Vanilla checks just encased into a function for reuse.
	if not self:can_take_damage(attack_data, damage_info) then
		return
	end

	local pm = managers.player
	local t = pm:player_timer():time()
	--local armor_dodge_mult = pm:body_armor_value("dodge_grace", nil, 0) or 1
	local grace_bonus = self._dmg_interval + self._dodge_interval
	if self._yakuza_bonus_grace then
		self._yakuza_bonus_grace = nil
		local yakuza_grace_ratio = 2.5 * (1 - self:health_ratio())
		if grace_bonus then
			grace_bonus = math.min(grace_bonus * yakuza_grace_ratio, 0.9)
		else
			grace_bonus = math.min(self._dmg_interval * yakuza_grace_ratio, 0.9)
		end
	end
	if attack_data.damage > 0 then
		self:fill_dodge_meter(self._dodge_points) --Getting attacked fills your dodge meter by your dodge stat.
		if self._dodge_meter >= 1.0 then --Dodge attacks if your meter is at '100'.
			self._unit:sound():play("Play_star_hit")
			if attack_data.damage > 0 then
				--managers.player:apply_slow_debuff(0.5, 0.5, nil, true)
				self._unit:movement():subtract_stamina(6.75)
				self:fill_dodge_meter(-1.0) --If attack is dodged, subtract '100' from the meter.
				self:_send_damage_drama(attack_data, 0)
				if grace_bonus then
					self._next_allowed_dmg_t = Application:digest_value(t + grace_bonus, true)
				end
			end
			self:_call_listeners(damage_info)
			self:play_whizby(attack_data.col_ray.position)
			self:_hit_direction(attack_data.attacker_unit:position(), attack_data.col_ray and attack_data.col_ray.ray or damage_info.attack_dir)
			self._last_received_dmg = math.huge --Makes the grace period from dodging effectively impossible to pierce.
			if not self:is_friendly_fire(attacker_unit, true) then
				managers.player:send_message(Message.OnPlayerDodge, nil, attack_data) --Call skills that listen for dodging.
			end
			return	
		end
	end

	if attacker_unit:base()._tweak_table == "tank" then
		managers.achievment:set_script_data("dodge_this_fail", true)
	end
	
	local shake_armor_multiplier = pm:body_armor_value("damage_shake") * pm:upgrade_value("player", "damage_shake_multiplier", 1)
	local gui_shake_number = tweak_data.gui.armor_damage_shake_base / shake_armor_multiplier
	gui_shake_number = gui_shake_number + pm:upgrade_value("player", "damage_shake_addend", 0)
	shake_armor_multiplier = tweak_data.gui.armor_damage_shake_base / gui_shake_number
	local shake_multiplier = math.clamp(attack_data.damage, 0.2, 5) * shake_armor_multiplier
	self._unit:camera():play_shaker("player_land", 0.3 * shake_multiplier)
	self._unit:camera():play_shaker("player_bullet_damage", 1 * shake_multiplier)
	managers.rumble:play("damage_bullet")
	
	if not self:_apply_damage(attack_data, damage_info, "fire", t) then
		return
	end
	
	local hit_pos = mvector3.copy(self._unit:movement():m_com())
	local attack_dir = nil
	if attacker_unit then
		attack_dir = hit_pos - attacker_unit:position()
		mvector3.normalize(attack_dir)
	else
		attack_dir = self._unit:rotation():y()
	end	

	managers.game_play_central:sync_play_impact_flesh(hit_pos, attack_dir)
	
	--Apply slow debuff if bullet has one.
	if alive(attacker_unit) and tweak_data.character[attacker_unit:base()._tweak_table] and tweak_data.character[attacker_unit:base()._tweak_table].slowing_bullets and alive(self._unit) and not self._unit:movement():current_state().driving then
		local slow_data = tweak_data.character[attacker_unit:base()._tweak_table].slowing_bullets
		if slow_data.taunt then
			attacker_unit:sound():say("post_tasing_taunt")
		end
		managers.player:apply_slow_debuff(slow_data.duration, slow_data.power, true)
	end
	
	return 
end

-- Added a logic to allow simple damage to hit HP directly, for Stoic's damage-over-time.
-- If `attack_data.direct_health_damage` is true, armour is skipped, and the attack damages HP directly.
function PlayerDamage:damage_simple(attack_data)
	local damage_info = {
		result = {
			type = "hurt",
			variant = attack_data.variant
		}
	}

	if self._god_mode or self._invulnerable or self._mission_damage_blockers.invulnerable then
		self:_call_listeners(damage_info)

		return
	elseif self:incapacitated() then
		return
	elseif self._unit:movement():current_state().immortal then
		return
	end

	self._unit:sound():play("player_hit")

	attack_data.damage = managers.player:modify_value("damage_taken", attack_data.damage, attack_data)

	if self._bleed_out then
		self:_bleed_out_damage(attack_data)

		return
	end

	self:mutator_update_attack_data(attack_data)
	self:_check_chico_heal(attack_data)

	local armor_reduction_multiplier = 0
	local health_subtracted = 0

	if self:get_real_armor() <= 0 then
		armor_reduction_multiplier = 1
	end

	if not attack_data.direct_health_damage then
		health_subtracted = self:_calc_armor_damage(attack_data)
		attack_data.damage = attack_data.damage * armor_reduction_multiplier
	end

	health_subtracted = health_subtracted + self:_calc_health_damage(attack_data)

	self:_call_listeners(damage_info)
end

function PlayerDamage:damage_melee(attack_data)
	-- Imagine trying to punch a guy inside of a moving car...
	if self._unit:movement():current_state().driving then
		return
	end

	local attacker_unit = attack_data.attacker_unit
	local attacker_char_tweak = tweak_data.character[attacker_unit:base()._tweak_table]
	local damage_info = {
		result = {type = "hurt", variant = "melee"},
		attacker_unit = attacker_unit
	}

	-- This part doesn't appear to be used at all
	-- if can_shield_knock and hit_unit:in_slot(8) and alive(hit_unit:parent()) and not hit_unit:parent():character_damage():is_immune_to_shield_knockback() then
	-- 	shield_knock = true
	-- 	character_unit = hit_unit:parent()
	-- end
	if self._unit:movement():current_state().in_melee and self._unit:movement():current_state():in_melee() and not tweak_data.blackmarket.melee_weapons[managers.blackmarket:equipped_melee_weapon()].chainsaw then
		--prevent the player from countering Dozers, Spring, Hatman or other players through FF, for obvious reasons
		if alive(attacker_unit) and attacker_unit:base() and not attacker_unit:base().is_husk_player then
			local shield_counter = managers.player:has_category_upgrade("player", "counter_strike_spooc_sprint") --no sense in making a new skill for shield counters
			local is_shield = not shield_counter and attacker_unit:base().has_tag and attacker_unit:base():has_tag("shield")
			local is_titan_shield = attacker_unit:base().has_tag and attacker_unit:base():has_tag("shield_titan")
			local is_dozer = attacker_unit:base().has_tag and attacker_unit:base():has_tag("tank")
			local is_sproing = attacker_unit:base().has_tag and attacker_unit:base():has_tag("spring")
			local is_scary_sproing = attacker_unit:base().has_tag and attacker_unit:base():has_tag("headless_hatman")

			if not is_dozer and not is_sproing and not is_scary_sproing and not is_titan_shield and not is_shield then
				self._unit:movement():current_state():discharge_melee()
				
				return "countered"
			end
		end
	end
	
	if not self:can_take_damage(attack_data, damage_info) then
		return
	end
	
	--Unit specific player state changing shenanigans.
	local pm = managers.player
	local player_unit = managers.player:player_unit()
	local last_criminal = self:is_last_criminal()

	if alive(attacker_unit) then
		if attacker_char_tweak and attacker_char_tweak.tase_on_melee then
			attacker_unit:sound():say("post_tasing_taunt")
	
			if pm:current_state() == "standard" or pm:current_state() == "carry" or pm:current_state() == "bipod" then
				if pm:current_state() == "bipod" then
					self._unit:movement()._current_state:exit(nil, "tased")
				end

				self._unit:movement():on_non_lethal_electrocution()
				pm:set_player_state("tased")
			end		
		elseif attacker_char_tweak and attacker_char_tweak.cuff_on_melee and not last_criminal then
			if attacker_unit:base()._tweak_table == "autumn" then
				attacker_unit:sound():say("i03", true, nil, true)
			end
			if pm:current_state() == "standard" or pm:current_state() == "carry" then
				pm:set_player_state("arrested")
			elseif pm:current_state() == "bipod" then
				self._unit:movement()._current_state:exit(nil, "standard")
				pm:set_player_state("arrested")				
			end
		--If the player's in the bipod state, punch them out if they're not getting cuffed or tased
		else
			if pm:current_state() == "bipod" then
				self._unit:movement()._current_state:exit(nil, "standard")
				pm:set_player_state("standard")
			end					
		end

	end	
	
	--Uncloak Autumn/Titancloakers on melee strike
	if attacker_unit:base()._tweak_table == "autumn" or attacker_unit:base()._tweak_table == "spooc_titan" then
		if attacker_unit:movement():cloaked() and math.random() < (attacker_char_tweak.uncloak_on_melee_chance or 0.5) then
			attacker_unit:movement():set_cloaked(false, true)
		end	
	end

	local blood_effect = attack_data.melee_weapon and attack_data.melee_weapon == "weapon"
	blood_effect = blood_effect or attack_data.melee_weapon and tweak_data.weapon.npc_melee[attack_data.melee_weapon] and tweak_data.weapon.npc_melee[attack_data.melee_weapon].player_blood_effect or false
	if blood_effect then
		local pos = mvec1

		mvector3.set(pos, self._unit:camera():forward())
		mvector3.multiply(pos, 20)
		mvector3.add(pos, self._unit:camera():position())

		local rot = self._unit:camera():rotation():z()

		World:effect_manager():spawn({
			effect = Idstring("effects/payday2/particles/impacts/blood/blood_impact_a"),
			position = pos,
			normal = rot
		})
	end
	
	if attacker_unit:base()._tweak_table == "tank" then
		managers.achievment:set_script_data("dodge_this_fail", true)
	end

	local shake_armor_multiplier = pm:body_armor_value("damage_shake") * pm:upgrade_value("player", "damage_shake_multiplier", 1)
	local gui_shake_number = tweak_data.gui.armor_damage_shake_base / shake_armor_multiplier
	gui_shake_number = gui_shake_number + pm:upgrade_value("player", "damage_shake_addend", 0)
	shake_armor_multiplier = tweak_data.gui.armor_damage_shake_base / gui_shake_number
	local shake_multiplier = math.clamp(attack_data.damage, 0.2, 1) * shake_armor_multiplier
	local push_multiplier = math.clamp( (((attacker_char_tweak and attacker_char_tweak.melee_push_multiplier) or 1) * self._melee_push_multiplier) * shake_armor_multiplier , 1, 1.5 )
	managers.rumble:play("damage_bullet")
	
	local t = pm:player_timer():time()
	if not self:_apply_damage(attack_data, damage_info, "melee", t) then
		return
	end

	local force_crouch = attacker_char_tweak and attacker_char_tweak.melee_force_crouch
	--[[ --doesn't get used, unsure what it might've been for but I'm leaving it in the event it was for something awaiting implementation
	if alive(attacker_unit) and attacker_unit:base() then
		is_shield = attacker_unit:base().has_tag and attacker_unit:base():has_tag("shield") and true
	end
	--]]

	--Apply slow debuff/concussion effect if melee has one.
	local attacker_tweak = alive(attacker_unit) and tweak_data.character[attacker_unit:base()._tweak_table] and tweak_data.character[attacker_unit:base()._tweak_table]
	if alive(self._unit) and not self._unit:movement():current_state().driving and attacker_tweak then
		if attacker_tweak.ewgf then
			local slow_data = attacker_tweak.ewgf

			managers.player:apply_slow_debuff(slow_data.duration, slow_data.power, true)
		end
		if attacker_tweak.melee_concuss then
			local concuss_data = attacker_tweak.melee_concuss
			local concuss_mul = concuss_data and concuss_data.mul or 1
			local concuss_sound = concuss_data and concuss_data.sound_duration
			local concuss_sound_mul = concuss_sound and concuss_sound.mul or 1

			managers.environment_controller:set_concussion_grenade(self._unit:movement():m_head_pos(), true, 0, 0, conc_mul, true, true)
			self:on_concussion(concuss_sound_mul, false, concuss_sound)
		end
	end

	--Apply changes to melee push camera effect, cap effects of it so even players with insane armor can tell they were meleed.
	local vars = {
		"melee_hit",
		"melee_hit_var2"
	}
	self._unit:camera():play_shaker(vars[math.random(#vars)], math.max(shake_multiplier * push_multiplier, 0.25))
	self._unit:movement():current_state()._d_scope_t = 0.6

	local in_air = self._unit:movement():current_state():in_air()
	local hit_in_air = self._unit:movement():current_state()._enemy_hit_in_air
	
	--Apply changes to actual melee push, this *can* be reduced to 0. Also don't allow players in bleedout to be pushed.
	--Also don't allow for multiple pushes if in the air
	if not self._bleed_out and not hit_in_air then
		push_multiplier = push_multiplier * ((in_air and 0.6) or 1) --reduced pushback if in the air
		mvector3.multiply(attack_data.push_vel, push_multiplier)
		self._unit:movement():current_state():push(attack_data.push_vel, true, 0.2, not force_crouch and true, force_crouch)
		if in_air then
			self._unit:movement():current_state()._enemy_hit_in_air = true
		end
	end
	
	return
end

function PlayerDamage:is_last_criminal()
	local all_criminals = managers.groupai:state():all_char_criminals()
	for u_key, u_data in pairs(all_criminals) do
		if not u_data.status and self._unit:key() ~= u_key then
			return nil
		end
	end
	return true
end

function PlayerDamage:damage_explosion(attack_data)
	local damage_info = {
		result = {
			variant = "explosion",
			type = "hurt"
		}
	}

	if not self:can_take_damage(attack_data, damage_info) then
		return
	end
	local attacker_unit = attack_data.attacker_unit
	local movement_ext = attacker_unit and alive(attacker_unit) and attacker_unit:movement()
	if attacker_unit and alive(attacker_unit) and attacker_unit ~= self._unit and movement_ext and movement_ext:team() == self._unit:movement():team() and self:is_friendly_fire(attacker_unit, true) then
		return
	end

	local attack_pos = attack_data.position or attack_data.col_ray.position or attack_data.attacker_unit and alive(attack_data.attacker_unit) and attack_data.attacker_unit:position()
	local distance = mvector3.distance(attack_pos, self._unit:position())

	if not attack_data.range then
		attack_data.range = distance
	end

	if attack_data.range < distance then
		return
	end

	--Keep max damage in mind to determine push force.
	local max_damage = attack_data.damage
	
	--Explosions have some special case damage calc stuff that other damage types don't have.
	attack_data.damage = managers.modifiers:modify_value("PlayerDamage:OnTakeExplosionDamage", attack_data.damage) --Gage explosion immunity bonus sets explosive damage to 0, which causes an early return.
	attack_data.damage = attack_data.damage * math.pow((1 - distance / attack_data.range), attack_data.curve_pow or 1) --Outside of that, apply falloff to the explosion damage.

	local t = managers.player:player_timer():time()
	if not self:_apply_damage(attack_data, damage_info, "explosion", t, distance) then
		return
	end

	if attack_data.damage ~= 0 then
		local push_vec = self._unit:movement():m_head_pos() - attack_pos
		mvector3.normalize(push_vec)

		local final_damage = attack_data.damage
		local dmg_lerp_value = math.clamp(final_damage, 1, max_damage) / max_damage
		local push_force = math.lerp(30, 300, dmg_lerp_value)

		self._unit:movement():push(push_vec * push_force)
	end
end

function PlayerDamage:damage_fire(attack_data)
	if attack_data.is_hit then
		return self:damage_fire_hit(attack_data)
	end

	local damage_info = {
		result = {
			variant = "explosion",
			type = "hurt"
		}
	}

	if not self:can_take_damage(attack_data, damage_info) then
		return
	end

	local attack_pos = attack_data.position or attack_data.col_ray.position or attack_data.attacker_unit and alive(attack_data.attacker_unit) and attack_data.attacker_unit:position()
	local distance = mvector3.distance(attack_pos, self._unit:position())

	if not attack_data.range then
		attack_data.range = distance
	end

	if attack_data.range < distance then
		return
	end

	local t = managers.player:player_timer():time()
	self:_apply_damage(attack_data, damage_info, "fire", t)
end

--Does not use _apply_damage, instead uses its own stuff.
function PlayerDamage:damage_killzone(attack_data)
	local damage_info = {
		result = {
			variant = "killzone",
			type = "hurt"
		}
	}

	if self._god_mode or self._invulnerable or self._mission_damage_blockers.invulnerable then
		self:_call_listeners(damage_info)
		return
	elseif self:incapacitated() then
		return
	elseif self._unit:movement():current_state().immortal then
		return
	end

	self._ally_attack = false --Allies have no way of triggering this, and this does not go through the usual apply_damage function.

	if 0 < self:get_real_armor() then
		self._unit:sound():play("player_hit")
	else
		self._unit:sound():play("player_hit_permadamage")
	end

	if attack_data.instant_death then
		self:set_armor(0)
		self:set_health(0)
		self:_send_set_armor()
		self:_send_set_health()
		managers.hud:set_player_health({
			current = self:get_real_health(),
			total = self:_max_health(),
			revives = Application:digest_value(self._revives, false)
		})
		self:_set_health_effect()
		self:_damage_screen()
		self:_check_bleed_out(nil)
	else
		self:_hit_direction(attack_data.col_ray.origin, attack_data.col_ray.ray)

		if self._bleed_out then
			return
		end

		local armor_reduction_multiplier = 0
		if self:get_real_armor() <= 0 then
			attack_data.damage = managers.player:modify_value("damage_taken", attack_data.damage, attack_data)
			armor_reduction_multiplier = 1
		end

		self:mutator_update_attack_data(attack_data)
		self:_check_chico_heal(attack_data)

		local health_subtracted = self:_calc_armor_damage(attack_data)
		attack_data.damage = attack_data.damage * armor_reduction_multiplier

		--Ignores deflection and Stoic, just like it should for all other forms of DR.
		health_subtracted = health_subtracted + self:_calc_health_damage_no_deflection(attack_data)
	end

	self:_call_listeners(damage_info)
end

function PlayerDamage:stun_hit(attack_data)
	return nil --self:damage_tase(attack_data)
end

--Refactored from vanilla. Applies damage linearly on a % basis starting with damage then health. 
local height_limit = 300 --Point at which players start taking armor damage.
local damage_limit = 650 --Point at which players start taking health damage and slow.
local death_limit = 950 --Point at which players instantly die.
function PlayerDamage:damage_fall(data)
	local damage_info = {
		result = {
			variant = "fall",
			type = "hurt"
		}
	}
	local is_free_falling = self._unit:movement():current_state_name() == "jerry1"

	local fall_height = data.height

	--Checks that player can actually take fall damage.
	if self._god_mode and not is_free_falling or self._invulnerable or self._mission_damage_blockers.invulnerable then
		self:_call_listeners(damage_info)
		return
	elseif self:incapacitated() then
		return
	elseif self._unit:movement():current_state().immortal then
		return
	elseif self._mission_damage_blockers.damage_fall_disabled then
		return
	elseif data.height < height_limit then
		return
	elseif self._bleed_out and not is_free_falling then
		self._unit:sound():play("player_hit")
		managers.environment_controller:hit_feedback_down()
		managers.hud:on_hit_direction(Vector3(0, 0, -1), die and HUDHitDirection.DAMAGE_TYPES.HEALTH or HUDHitDirection.DAMAGE_TYPES.ARMOUR, 0)

		return
	end

	--Determine damage taken.
	local armor_damage = self:_max_armor()
	local health_damage_ratio = 1
	local health_damage = self:_max_health()
	if death_limit > fall_height then --If fall is not lethal, then calculate actual damage taken.
		armor_damage = math.clamp((fall_height - height_limit)/(damage_limit - height_limit), 0, 1) * armor_damage
		health_damage_ratio = math.clamp((fall_height - damage_limit)/(death_limit - damage_limit), 0, 1)
		health_damage = health_damage_ratio * health_damage
	else
		self._check_berserker_done = false
		
		managers.player:force_end_copr_ability()

		--Falling without a parachute.
		if is_free_falling then
			self._revives = Application:digest_value(1, true)
			
			self:_send_set_revives()
		end
	end

	--Deal damage.
	self:change_armor(-armor_damage)
	self:change_health(-health_damage)

	managers.environment_controller:hit_feedback_down()
	if health_damage == 0 then --Armor damage taken.
		self._unit:sound():play("player_hit")
		managers.hud:on_hit_direction(Vector3(0, 0, 0), HUDHitDirection.DAMAGE_TYPES.ARMOUR, 0)
	else --Health damage taken.
		self._unit:sound():play("player_hit_permadamage")
		managers.hud:on_hit_direction(Vector3(0, 0, 0), HUDHitDirection.DAMAGE_TYPES.HEALTH, 0)
		managers.player:apply_slow_debuff(5 * math.max(health_damage_ratio, 0.2), 0.8) --Very large falls break ur legs.

		--Alert nearby enemies.
		local new_alert = {
			"vo_cbt",
			self._unit:movement():m_head_pos(),
			tweak_data.player.fall_damage_alert_size,
			self._unit:movement():SO_access(),
			self._unit
		}
		managers.groupai:state():propagate_alert(new_alert)
	end

	SoundDevice:set_rtpc("shield_status", 0)

	self._bleed_out_blocked_by_movement_state = nil

	managers.hud:set_player_health({
		current = self:get_real_health(),
		total = self:_max_health(),
		revives = Application:digest_value(self._revives, false)
	})

	self:_send_set_armor()
	self:_send_set_health()
	self:_set_health_effect()
	self:_damage_screen()
	self:_check_bleed_out(nil, true, nil, true)
	self:_call_listeners(damage_info)

	return true
end

Hooks:PostHook(PlayerDamage, "on_downed", "res_on_downed", function(self)
	self:clear_delayed_healing()
end)

Hooks:PostHook(PlayerDamage, "_regenerated" , "ResRegenerated" , function(self, no_messiah)
	--Apply new method to handle refilling messiah charges.
	if no_messiah then
		managers.player:refill_messiah_charges()
	end

	--Remove What Doesn't Kill DA.
	managers.player:set_damage_absorption(
		"down_absorption",
		0
	)
end)

--Include deflection in calcs. Doesn't work in cases where armor is pierced, but I can't be assed to fix it.
--Also ignores temp hp in max health calcs. Not important for now, but may be in the future.
function PlayerDamage:_check_chico_heal(attack_data, dodge_clamp)
	if managers.player:has_activate_temporary_upgrade("temporary", "chico_injector") then
		local dmg_to_hp_ratio = managers.player:temporary_upgrade_value("temporary", "chico_injector", 0)

		if managers.player:has_category_upgrade("player", "chico_injector_low_health_multiplier") then
			local upg_values = managers.player:upgrade_value("player", "chico_injector_low_health_multiplier")

			if self:health_ratio() < upg_values[1] then
				dmg_to_hp_ratio = dmg_to_hp_ratio + upg_values[2]
			end
		end

		local max_health_conversion = dodge_clamp and math.min(attack_data.damage, self:_max_armor()) or attack_data.damage
		local health_received = max_health_conversion * dmg_to_hp_ratio

		if self._armor_broken then
			local deflection = math.max(self._deflection - (managers.player:upgrade_value("player", "frenzy_deflection", 0) * (1 - self:health_ratio())), self._max_deflection)
			health_received = health_received * deflection
		end

		if managers.player:has_category_upgrade("player", "chico_injector_health_to_speed") and self:_max_health_orig() < self:get_real_health() + health_received then
			self._injector_overflow = self._injector_overflow or 0
			local diff = self:_max_health_orig() - self:get_real_health()

			self:restore_health(diff, true)

			health_received = health_received - diff
			self._injector_overflow = self._injector_overflow + health_received
			local upg_values = managers.player:upgrade_value("player", "chico_injector_health_to_speed")
			local times = math.floor(self._injector_overflow / upg_values[1])

			managers.player:speed_up_grenade_cooldown(upg_values[2] * times)

			self._injector_overflow = self._injector_overflow - upg_values[1] * times
		else
			self:restore_health(health_received, true)
		end
	end
end

--This mechanic is disabled to give players predictable armor regen.
function PlayerDamage:_upd_suppression(t, dt)
	--nothing
end

function PlayerDamage:revive(silent)
	if Application:digest_value(self._revives, false) == 0 then
		self._revive_health_multiplier = nil
		return
	end
	local arrested = self:arrested()
	
	managers.player:set_player_state("standard")
	
	--Leech stuff
	managers.player:remove_copr_risen_cooldown()
	
	if not silent then
		PlayerStandard.say_line(self, "s05x_sin")
	end
	self._bleed_out = false
	self._incapacitated = nil
	self._downed_timer = nil
	self._downed_start_time = nil

	--Skip this if player was also downed by a cloaker kick/taser shock.
	if not arrested and not self._keep_health_on_revive then	
		self:set_health(self:_max_health() * (tweak_data.player.damage.REVIVE_HEALTH_STEPS[self._revive_health_i] + (self._revive_health_multiplier or 0) + managers.player:upgrade_value("player", "extra_revive_health", 0)) * managers.player:upgrade_value("player", "revived_health_regain", 1))
		
		self:set_armor(self:_max_armor())
		self._revive_health_i = math.min(#tweak_data.player.damage.REVIVE_HEALTH_STEPS, self._revive_health_i + 1)
		self._revive_miss = 2
	end
	self._keep_health_on_revive = false --reset cloaker kick/taser shock flag.
	self:_regenerate_armor()
	local revive_temp_health = managers.player:upgrade_value("player", "revive_temp_health", 0) * self._max_health_reduction
	self:_change_temp_health(revive_temp_health)
	local max_health = self:_max_health()
	self._health = Application:digest_value(math.clamp(self._health_without_temp + self._temp_health, 0, max_health), true)
	managers.hud:set_player_health({
		current = self:get_real_health(),
		total = self:_max_health(),
		revives = Application:digest_value(self._revives, false)
	})
	self:_send_set_health()
	self:_set_health_effect()
	managers.hud:pd_stop_progress()
	self._revive_health_multiplier = nil
	self._listener_holder:call("on_revive")

	--Add Yakuza survive one hit icon.
	--Done on revive for intuitiveness.
	self._can_survive_one_hit = managers.player:has_category_upgrade("player", "survive_one_hit")
	if self._can_survive_one_hit then
		managers.hud:add_skill("survive_one_hit")
	end

	if managers.player:has_inactivate_temporary_upgrade("temporary", "revived_damage_resist") then
		managers.player:activate_temporary_upgrade("temporary", "revived_damage_resist")
	end
	if managers.player:has_inactivate_temporary_upgrade("temporary", "increased_movement_speed") then
		managers.player:activate_temporary_upgrade("temporary", "increased_movement_speed")
	end
	if managers.player:has_category_upgrade("player", "dodge_on_revive") then --Rogue dodge meter bonus on revive.
		self:fill_dodge_meter(3.0, true)
	end
	if managers.player:has_category_upgrade("player", "revive_reload") then
		managers.player:reload_weapons(true)
	end

	--Update What Doesn't Kill
	managers.player:set_damage_absorption(
		"down_absorption",
		managers.player:upgrade_value("player", "damage_absorption_low_revives", 0) * self:get_missing_revives()
	)

	if MusicManager.set_volume_multiplier then
		managers.music:set_volume_multiplier("downed", 1, 1)
	end
end

--First Aid Kit healing.
function PlayerDamage:band_aid_health()
	if managers.platform:presence() == "Playing" and (self:arrested() or self:need_revive()) then
		return
	end

	self:change_health(tweak_data.upgrades.values.first_aid_kit.heal_amount * self._healing_reduction)
	self._said_hurt = false
end

--Doctor Bag Healing.
function PlayerDamage:recover_health()
	if managers.platform:presence() == "Playing" and (self:arrested() or self:need_revive()) then
		return
	end

	self:restore_health(tweak_data.upgrades.values.doctor_bag.heal_amount) --Initial % heal.
	managers.player:activate_temporary_upgrade("temporary", "doctor_bag_health_regen")  --Heal over time.
end

--Returns number of lives used up. Is relied on for What Doesn't Kill calcs.
function PlayerDamage:get_missing_revives()
	return self._lives_init + managers.player:upgrade_value("player", "additional_lives", 0) - self:get_revives()
end

function PlayerDamage:_calc_health_damage_no_deflection(attack_data)
	local health_subtracted = 0
	health_subtracted = self:get_real_health()
	if managers.player:has_category_upgrade("player", "dodge_stacking_heal") and attack_data.damage > 0.0 then --End Rogue health regen.
		self._damage_to_hot_stack = {}
		self._hot_decay_t = nil
		self._hot_next_heal_t = nil
		managers.hud:set_stacks(self._hot_type, #self._damage_to_hot_stack)
		managers.hud:start_buff(self._hot_type, 0)
	end

	local attacker_unit = attack_data and attack_data.attacker_unit
	local self_damage = attacker_unit and alive(attacker_unit) and attacker_unit == self._unit

	if attack_data.damage > 0 then
		local t = Application:time()
		local pm = managers.player
		local socio_hurt_t = pm:has_category_upgrade("player", "buildup_meter") and not pm:has_category_upgrade("player", "buildup_meter_earl")
		if not self_damage and not self._ally_attack and socio_hurt_t and t > (self._buildup_meter_hurt_t or 0) and pm._buildup_meter then
			local hurt_decay_mod = (pm:has_category_upgrade("player", "buildup_meter_hurt_decay_mod") and pm:upgrade_value("player", "buildup_meter_hurt_decay_mod", 0)) or 0
			local hurt_decay = pm:upgrade_value("player", "buildup_meter", 0).hurt_decay + hurt_decay_mod
			local hurt_t_mod = (pm:has_category_upgrade("player", "buildup_meter_quickening") and (math.floor(self:_raw_max_armor()/pm:upgrade_value("player", "buildup_meter_quickening",0).armor_steps) * pm:upgrade_value("player", "buildup_meter_quickening", 0).hurt_t_mod)) or 0
			local hurt_t = pm:upgrade_value("player", "buildup_meter", 0).hurt_t
			local groupai = managers.groupai and managers.groupai:state()
			local additional_players = ((groupai and math.min((groupai:num_alive_criminals() or 1) - 1, 3)) or 0) * tweak_data.upgrades.socio_affinity_bonus_steps
			local combo_t_mod = (pm:has_category_upgrade("player", "buildup_meter_zack") and pm:upgrade_value("player", "buildup_meter_zack", 0).combo_t_mod) or 0
			local combo_t = pm:upgrade_value("player", "buildup_meter", 0).combo_t + additional_players + combo_t_mod
			pm._buildup_meter = math.max( 0, managers.player._buildup_meter - hurt_decay )
			pm._buildup_meter_t = combo_t
			managers.hud:start_buff("sociopath", pm._buildup_meter_t)
			managers.hud:set_stacks("sociopath", pm._buildup_meter)
			self._buildup_meter_hurt_t = t + hurt_t
		end
	end
	
	attack_data.damage = attack_data.damage * managers.player:upgrade_value("player", "real_health_damage_reduction", 1)

	--OFFYERROCKER'S MERC PERK DECK
	--[ [
		local kmerc_proc_invuln = false
		if not self_damage and attack_data.damage >= health_subtracted then
			if managers.player:has_category_upgrade("player","kmerc_fatal_triggers_invuln") then
				local kmerc_invuln_data = managers.player:upgrade_value("player","kmerc_fatal_triggers_invuln")
				if managers.player:get_property("kmerc_invuln_ready") then
					local endure_health = kmerc_invuln_data.hp
					local max_invuln_duration = kmerc_invuln_data.duration
					managers.player:set_property("kmerc_invuln_ready",false)
					managers.player:activate_temporary_property("kmerc_invuln",max_invuln_duration,max_invuln_duration)
					self:set_health(endure_health)
					
					local mov_ext = self._unit:movement()
					if mov_ext and mov_ext:running() then
						local player_state = mov_ext:current_state()
						player_state:_end_action_running(managers.player:player_timer():time())
						player_state:set_running(false)
					end
					
					kmerc_proc_invuln = true
				end
			end
		end
	--]]

	if not kmerc_proc_invuln then
		self:change_health(-attack_data.damage)
	end

	health_subtracted = health_subtracted - self:get_real_health()

	self:biker_lose_stacks_on_damage(health_subtracted, tweak_data.upgrades.biker_damage_weighs_for_stack_loss.health or 2)
	
	if not self_damage and not self._ally_attack and managers.player:has_activate_temporary_upgrade("temporary", "copr_ability") and health_subtracted > 0 then
		local teammate_heal_level = managers.player:upgrade_level_nil("player", "copr_teammate_heal")

		if teammate_heal_level and self:get_real_health() > 0 then
			self._unit:network():send("copr_teammate_heal", teammate_heal_level)
		end
	end
	
	if not self_damage and self._has_mrwi_health_invulnerable then
		local health_threshold = self._mrwi_health_invulnerable_threshold or 0.25
		local is_cooling_down = managers.player:get_temporary_property("mrwi_health_invulnerable", false)

		if self:health_ratio() <= health_threshold and not is_cooling_down then
			local cooldown_time = self._mrwi_health_invulnerable_cooldown or 30

			managers.player:activate_temporary_upgrade("temporary", "mrwi_health_invulnerable")
			managers.player:activate_temporary_property("mrwi_health_invulnerable", cooldown_time, true)
		end
	end	
		
	local trigger_skills = table.contains({
		"bullet",
		"explosion",
		"melee",
		"delayed_tick"
	}, attack_data.variant)
	local ignore_reduce_revive = self:check_ignore_reduce_revive()
	
	if not self_damage and self:get_real_health() == 0 and trigger_skills then
		self:_chk_cheat_death(ignore_reduce_revive)
	end
	
	if attack_data.variant ~= "delayed_tick" then
		self:_damage_screen()
	end
	self:_check_bleed_out(trigger_skills, nil, ignore_reduce_revive, self_damage)
	managers.hud:set_player_health({
		current = self:get_real_health(),
		total = self:_max_health(),
		revives = Application:digest_value(self._revives, false)
	})
	self:_send_set_health()
	self:_set_health_effect()
	managers.statistics:health_subtracted(health_subtracted)

	--OFFYERROCKER'S MERC PERK DECK
	--[ [
		if not kmerc_proc_invuln and managers.player:has_category_upgrade("player","kmerc_bloody_armor") and not self._kmerc_bloody_armor_t and not self_damage then
			if health_subtracted > 0 then
				self._kmerc_bloody_armor_t = 1
				if self:health_ratio() <= 0.3 then
					self:change_armor(health_subtracted * 0.5)
				end
			end
		end
	--]]

	return health_subtracted
end

--Applies deflection and stoic effects.
--Before you ask "where is this being called????" you can check the reasoning in "lua/sc/entry.lua"
function PlayerDamage:_res_calc_health_damage(attack_data)
	local attacker_unit = attack_data and attack_data.attacker_unit
	local self_damage = attacker_unit and alive(attacker_unit) and attacker_unit == self._unit

	if not self_damage then
		--OFFYERROCKER'S MERC PERK DECK
		--[ [
			if managers.player:get_temporary_property("kmerc_invuln") then
				return 0
			end
		
			if managers.player:has_category_upgrade("player","kmerc_reactive_absorption") then
				local max_health = self:_max_health()
				
				local base_damage = attack_data.damage
				local new_damage = (base_damage * max_health) / (base_damage + max_health)
				attack_data.damage = new_damage
			end
		--]]

		if attack_data.weapon_unit then
			local weap_base = alive(attack_data.weapon_unit) and attack_data.weapon_unit:base()
			local weap_tweak_data = weap_base and weap_base.weapon_tweak_data and weap_base:weapon_tweak_data()

			if weap_tweak_data and weap_tweak_data.slowdown_data then
				self:apply_slowdown(weap_tweak_data.slowdown_data)
			end
		end

		if managers.player:has_activate_temporary_upgrade("temporary", "mrwi_health_invulnerable") then
			return 0
		end	

		local deflection = math.max(self._deflection - (managers.player:upgrade_value("player", "frenzy_deflection", 0) * (1 - self:health_ratio())), self._max_deflection)
		if self:has_temp_health() then --Hitman deflection bonus.
			deflection = math.max(deflection - managers.player:upgrade_value("player", "temp_health_deflection", 0), self._max_deflection)
		end
		attack_data.damage = attack_data.damage * deflection --Apply Deflection DR.

		if not self._ally_attack then
			if self:get_real_armor() <= 0 then
				--Will look into tying this to Yakuza later if needed
				--self:fill_dodge_meter(self._dodge_points * 0.25)
			end
			attack_data.damage = managers.player:modify_value("damage_taken", attack_data.damage, attack_data) --Stoic damage delay. Done here so it applies to all health damage taken.
		end
	end
	
	return self:_calc_health_damage_no_deflection(attack_data)
end

Hooks:PostHook(PlayerDamage, "damage_tase" , "ResTaserTaunts" , function(self, attack_data)
	if cur_state == "tased" then
		if attack_data.attacker_unit:base()._tweak_table == "taser" or attack_data.attacker_unit:base()._tweak_table == "taser_titan" then
		   attack_data.attacker_unit:sound():say("post_tasing_taunt")
		end
	end	
end)

function PlayerDamage:on_copr_killshot()
	local copr_regen_grace = tweak_data.upgrades.copr_regen_grace or 1
	self._next_allowed_dmg_t = Application:digest_value(managers.player:player_timer():time() + copr_regen_grace, true)
	self._last_received_dmg = self:_max_health()
end

function PlayerDamage:_max_armor()
	local max_armor = self:_raw_max_armor()

	--[[
	--Stoic deletes armor.
	if managers.player:has_category_upgrade("player", "armor_to_health_conversion") then
		max_armor = 0
	end
	]]--
	
	if managers.player:has_category_upgrade("player", "armor_to_health_conversion") then
		local conversion_factor = (managers.player:upgrade_value("player", "armor_to_health_conversion") - managers.player:upgrade_value("player", "armor_to_health_refund")) * 0.01
		max_armor = max_armor * (1 - conversion_factor)
	end
	
	return max_armor
end

function PlayerDamage:_update_regenerate_timer(t, dt)
	local regenerate_timer_tick = dt * (self._regenerate_speed or 1)

	--Smoke grenade armor regen bonus.
	if self._in_smoke_bomb > 0 then
		regenerate_timer_tick = regenerate_timer_tick * tweak_data.upgrades.smoke_screen_armor_regen[1]
	end

	-- Biker's armour regen bonus.
	if managers.player:has_team_category_upgrade("player", "biker_armour_regen_bonus") then
		local cohesion_steps = managers.player:get_cohesion_stacks_as_treated()
		local extra_regen_timer_tick = 1 + managers.player:team_upgrade_value("player", "biker_armour_regen_bonus", 0) * cohesion_steps
		regenerate_timer_tick = regenerate_timer_tick * extra_regen_timer_tick
	end

	self._regenerate_timer = math.max(self._regenerate_timer - regenerate_timer_tick, 0)

	if self._regenerate_timer <= 0 then
		self:_regenerate_armor()
	end
end

function PlayerDamage:set_regenerate_timer_to_max()
	local mul = managers.player:body_armor_regen_multiplier(alive(self._unit) and self._unit:movement():current_state()._moving, self:health_ratio())
	local armor_regen_time = managers.player:body_armor_value("regen_delay", nil, 0) or tweak_data.player.damage.REGENERATE_TIME or 4
	self._regenerate_timer = armor_regen_time * mul
	self._regenerate_timer = self._regenerate_timer * managers.player:upgrade_value("player", "armor_regen_time_mul", 1)
	self._regenerate_speed = self._regenerate_speed or 1
	self._current_state = self._update_regenerate_timer
end

--Init function for dodge points to cache the value.
function PlayerDamage:set_dodge_points()
	local pm = managers.player
	self._dodge_points = (tweak_data.player.damage.DODGE_INIT 
		+ pm:body_armor_value("dodge")
		+ pm:skill_dodge_chance(false, false, false))
		or 0.0

	if self._dodge_points < tweak_data.projectiles.smoke_screen_grenade.dodge_chance and self._in_smoke_bomb > 0 then
		self._dodge_points = tweak_data.projectiles.smoke_screen_grenade.dodge_chance
	end

	if self._has_perk_underdog then
		self._dodge_points = self._dodge_points + pm:upgrade_value("player", "close_contact_dodge_addend", 0)
	elseif self._has_chico_dodge then
		self._dodge_points = self._dodge_points + pm:upgrade_value("player", "chico_injector_dodge_addend", 0)
	elseif self._temp_health_dodge then
		self._dodge_points = self._dodge_points + pm:upgrade_value("player", "temp_health_dodge_addend", 0)
	elseif self._pecm_active then
		self._dodge_points = self._dodge_points + pm:upgrade_value("player", "pocket_ecm_jammer_base", 0).dodge_addend
	end

	local current_diff = Global.game_settings.difficulty or "easy"
	local is_pro = Global.game_settings and Global.game_settings.one_down
	local difficulty_id = math.max(0, (tweak_data:difficulty_to_index(current_diff) or 0) - 2)			
	local diff_reduction = difficulty_id and ((((difficulty_id == 4 or difficulty_id == 5) and 0.35) or (difficulty_id == 6 and 0.25) or 0.45) - ((is_pro and 0.1) or 0)) or 0.45
	local grace_cap = (0.45 - (0.45 - diff_reduction))
	self._dodge_interval = math.clamp(self._dodge_points, 0, grace_cap)
	if self._dodge_points > 0 then
		managers.hud:unhide_dodge_panel(self._dodge_points)
	else
		managers.hud:hide_dodge_panel()
	end
end

function PlayerDamage:get_dodge_points()
	return self._dodge_points
end

--Adds to/Subtracts from dodge meter and updates hud element.
function PlayerDamage:fill_dodge_meter(dodge_added, overfill)
	if self._dodge_points and self._dodge_points > 0 and not self:is_downed() then
		if overfill or (self._dodge_meter >= 1.5 and dodge_added < 0) then
			self._dodge_meter = math.max(self._dodge_meter + dodge_added, 0.0)
		elseif self._dodge_meter < 1.5 then
			self._dodge_meter = math.max(math.min(self._dodge_meter + dodge_added, 1.5), 0.0)
		end
	else
		self._dodge_meter = 0.0
	end
end

--Adjusts dodge meter fill based on health ratio, used for Yakuza stuff.
function PlayerDamage:fill_dodge_meter_yakuza(percent_added)
	self:fill_dodge_meter(percent_added * self._dodge_points * (1 - self:health_ratio()))
end

--Sets flag for bonus grace time, used for Yakuza.
function PlayerDamage:give_yakuza_bonus_grace()
	local pm = managers.player
	if pm:has_category_upgrade("player", "melee_double_interval") then
		self._yakuza_bonus_grace = true
	end
end

--Called when players get kicked/tased. Applies damage and sets flag to true.
function PlayerDamage:cloak_or_shock_incap(damage)
	damage = damage * managers.player:damage_reduction_skill_multiplier("kick_or_shock")
	local damage_absorption = managers.player:damage_absorption()
	if damage_absorption > 0 then
		damage = math.max(0.1, damage - damage_absorption)
	end
	
	local deflection = math.max(self._deflection - (managers.player:upgrade_value("player", "frenzy_deflection", 0) * (1 - self:health_ratio())), self._max_deflection)
	if self:has_temp_health() then --Hitman deflection bonus.
		deflection = math.max(deflection - managers.player:upgrade_value("player", "temp_health_deflection", 0), self._max_deflection)
	end

	self:change_health(-1.0 * deflection * damage or 0.0)

	if self:get_real_health() == 0 then
		self:change_health(0.1)
	end
	self._keep_health_on_revive = true
end

function PlayerDamage:get_cocaine_stacks()
	local pm = managers.player
	local cocaine_dodge_regen = ((pm:get_local_cocaine_damage_absorption_ratio() or 0) / 10) * pm:upgrade_value("player", "cocaine_stack_absorption_multiplier", 1)

	return cocaine_dodge_regen
end

Hooks:PostHook(PlayerDamage, "update" , "ResDamageInfoUpdate" , function(self, unit, t, dt)
	local pm = managers.player
	self._in_smoke_bomb = 0.0
	self._selected_smoke_screen = nil

	if alive(self._unit) and self._unit.movement then
		local m_pos = self._unit:movement():m_pos()

		for _, smoke_screen in ipairs(pm:smoke_screens()) do
			if smoke_screen:is_in_smoke(m_pos) then
				if smoke_screen:mine() then
					self._in_smoke_bomb = 2.0
					self._selected_smoke_screen = smoke_screen
				elseif self._in_smoke_bomb < 1.0 then
					-- To cover the case where there are two Sicarios. Whoever threw their smoke bomb second would
					-- "overwrite" the other Sicario's full benefit.
					self._in_smoke_bomb = 1.0
					self._selected_smoke_screen = smoke_screen
				end
			end
		end
	end

	-- Stoic: delayed healing
	self:_update_delayed_healing(t, dt)

	--Has PECM
	local has_pecm_heal = managers.player:has_category_upgrade("team", "pocket_ecm_heal_on_kill")
	local player_inv = has_pecm_heal and self._unit.inventory and self._unit:inventory()
	local pecm_active = player_inv and player_inv._jammer_data
	if pecm_active ~= self._pecm_active then
		self._pecm_active = pecm_active
		self:set_dodge_points()
	end
	--Has Infil/Crook Dodge
	local has_perk_underdog = managers.player:has_category_upgrade("player", "close_contact_dodge_addend") and managers.player:has_activate_temporary_upgrade("temporary", "dmg_dampener_close_contact")
	if has_perk_underdog ~= self._has_perk_underdog then
		self._has_perk_underdog = has_perk_underdog
		self:set_dodge_points()
	end

	--Kingpin Injector
	local has_chico = managers.player:has_activate_temporary_upgrade("temporary", "chico_injector")
	if has_chico ~= self._has_chico_dodge then
		self._has_chico_dodge = has_chico
		self:set_dodge_points()
	end

	--Hitman Temp HP Dodge
	local has_temp_hp_dodge = managers.player:has_category_upgrade("player", "temp_health_dodge_addend") and self:has_temp_health()
	if has_temp_hp_dodge ~= self._temp_health_dodge then
		self._temp_health_dodge = has_temp_hp_dodge
		self:set_dodge_points()
	end

	if self._cached_in_smoke_bomb and self._cached_in_smoke_bomb ~= self._in_smoke_bomb then
		self:set_dodge_points()
	end

	self._cached_in_smoke_bomb = self._in_smoke_bomb

	--Frenzy inverse healing
	local healing_reduction_ratio = tweak_data.upgrades.frenzy_healing_reduction_ratio or 1
	self._healing_reduction = 1 * 1 - ( (pm:upgrade_value("player", "frenzy_deflection", 0) * healing_reduction_ratio) * (self:health_ratio()) )

	-- Biker: increased healing potency from Stick Together.
	if managers.player:has_team_category_upgrade("player", "biker_crew_heal_potency") then
		local potency_amount = managers.player:get_cohesion_stacks_as_treated()

		self._healing_reduction = self._healing_reduction + managers.player:team_upgrade_value("player", "biker_crew_heal_potency", 0) * potency_amount
	end

	--Add passive dodge increases. Start with bot dodge boost.
	local passive_dodge = pm:upgrade_value("team", "crew_add_dodge", 0)

	--Yakuza capstone skill.
	if self:health_ratio() < 1 then
		passive_dodge = passive_dodge + (1 - self:health_ratio()) * pm:upgrade_value("player", "dodge_regen_damage_health_ratio_multiplier", 0)
	end

	--Dodge meter boosts from being in your / your ally's smoke screen.
	if self._in_smoke_bomb == 2.0 then
		passive_dodge = passive_dodge + pm:upgrade_value("player", "sicario_multiplier", 0)
	elseif self._in_smoke_bomb == 1.0 and self._selected_smoke_screen then
		passive_dodge = passive_dodge + self._selected_smoke_screen:dodge_bonus()
	end

	--Maniac
	if managers.player:has_category_upgrade("player", "cocaine_stacking") then
		local cocaine_dodge_regen = self:get_cocaine_stacks()

		passive_dodge = passive_dodge + cocaine_dodge_regen
	end


	if alive(self._unit) and self._unit.movement and self._unit:movement() then
		local unit_movement = self._unit:movement() 
		local current_state = unit_movement and unit_movement.current_state and unit_movement:current_state()
		if unit_movement:zipline_unit() then
			passive_dodge = passive_dodge + pm:upgrade_value("player", "on_zipline_dodge_chance", 0)
		else
			if unit_movement and unit_movement:crouching() or (current_state and current_state._is_sliding) then --Burglar capstone skill + Duck and Cover
				passive_dodge = passive_dodge + pm:upgrade_value("player", "crouch_dodge_chance", 0)
				passive_dodge = passive_dodge + pm:upgrade_value("player", "crouch_dodge_chance_burglar", 0)
			end
			if unit_movement:running() or (current_state and (current_state._is_sliding or current_state._is_wallrunning)) then --Moving Target Aced
				local fatigue = (not self._unit:movement():is_above_stamina_threshold() and 0.5) or 1
				passive_dodge = passive_dodge + (pm:upgrade_value("player", "run_dodge_chance", 0) * fatigue)
			end
		end
	end

	self:fill_dodge_meter(self._dodge_points * dt * passive_dodge) --Apply passive dodge to meter.

	if self._dodge_meter ~= self._dodge_meter_prev then
		managers.hud:set_dodge_value(math.min(self._dodge_meter, 1.5)) --Update UI element once per frame.
		self._dodge_meter_prev = self._dodge_meter
	end

	--Leech Armor Regen (stolen from old Biker)
	if pm:has_category_upgrade("player", "biker_armor_regen") then
		self:tick_biker_armor_regen(dt)
	end

	-- Leech update HUD if max health changes
	if pm:has_activate_temporary_upgrade("temporary", "copr_ability") then
		local max_hp = self:_max_health()
		self._leech_max_hp_cache = self._leech_max_hp_cache or max_hp

		if self._leech_max_hp_cache ~= max_hp then
			self._leech_max_hp_cache = max_hp
			local static_damage_ratio = pm:upgrade_value("player", "copr_static_damage_ratio", 0) / math.max(self._leech_max_hp_cache, 0.01)
			managers.hud:set_copr_indicator(true, static_damage_ratio)
		end
	end

	--Hitman temporary hp drain over time.
	if self:has_temp_health() and self._next_temp_health_decay_t < t then
		self._next_temp_health_decay_t = t + 1
		self:change_health(-math.min(tweak_data.upgrades.temp_health_decay, self._temp_health))
	end

	--OFFYERROCKER'S MERC PERK DECK
		--This is not part of the original deck
		if self._kmerc_bloody_armor_t then
			self._kmerc_bloody_armor_t = self._kmerc_bloody_armor_t - dt
			if self._kmerc_bloody_armor_t < 0 then
				self._kmerc_bloody_armor_t = nil
			end
		end
end)

--Rewrote how stacks are added
function PlayerDamage:add_damage_to_hot()
	if self:need_revive() or self:dead() or self._check_berserker_done then
		return
	end

	local t = TimerManager:game():time()
	local tick_time = self._doh_data.tick_time or 1
	local total_ticks = (self._doh_data.total_ticks or 1) + managers.player:upgrade_value("player", "damage_to_hot_extra_ticks", 0)
	local stack_duration = total_ticks * tick_time

	if self:got_max_doh_stacks() then
		self._hot_decay_t = t + stack_duration

		if #self._damage_to_hot_stack > 0 then
			self._damage_to_hot_stack[1].duration = stack_duration
		end
		managers.hud:set_stacks(self._hot_type, #self._damage_to_hot_stack)
		managers.hud:start_buff(self._hot_type, stack_duration)
		return
	end

	table.insert(self._damage_to_hot_stack, { duration = stack_duration, next_tick = tick_time, ticks_left = total_ticks })
	self._hot_decay_t = t + stack_duration
	if not self._hot_next_heal_t then
		self._hot_next_heal_t = t + 0.01
	end

	managers.hud:set_stacks(self._hot_type, #self._damage_to_hot_stack)
	managers.hud:start_buff(self._hot_type, stack_duration)
end

--Deals with resmod's health regen changes.
function PlayerDamage:_upd_health_regen(t, dt)
	if self._health_regen_update_timer then
		self._health_regen_update_timer = self._health_regen_update_timer - dt

		if self._health_regen_update_timer <= 0 then
			self._health_regen_update_timer = nil
		end
	end

	if not self._health_regen_update_timer then
		local base_max_health = self:_max_health_orig() --Stops temp health from increasing % regen. 
		local real_max_health = self:_max_health_orig() + self._temp_health
		if self:get_real_health() < real_max_health then
			--No need to do health nonsense twice.
			self:restore_health(managers.player:health_regen() * base_max_health + managers.player:fixed_health_regen(), true)
			self._health_regen_update_timer = 5
		end
	end

	local stack_count = #self._damage_to_hot_stack
	local tick_time = self._doh_data.tick_time or 1
	if stack_count > 0 then
		if self._hot_next_heal_t and t >= self._hot_next_heal_t then
			local regen_rate = self._hot_amount * stack_count
			self:restore_health(regen_rate, true)
			self._hot_next_heal_t = t + tick_time
		end

		if self._hot_decay_t and t >= self._hot_decay_t then
			table.remove(self._damage_to_hot_stack, 1)

			if #self._damage_to_hot_stack > 0 then
				local total_ticks = (self._doh_data.total_ticks or 1) + managers.player:upgrade_value("player", "damage_to_hot_extra_ticks", 0)
				local next_duration = total_ticks * tick_time
				self._hot_decay_t = t + next_duration
				managers.hud:start_buff(self._hot_type, next_duration)
			else
				self._hot_decay_t = nil
				self._hot_next_heal_t = nil
			end
			managers.hud:set_stacks(self._hot_type, #self._damage_to_hot_stack)
		end
	end

	managers.hud:set_stacks(self._hot_type, #self._damage_to_hot_stack)

	-- Biker: Dig In Your Heels regen.
	if managers.player:has_team_category_upgrade("player", "biker_regen_health") then
		local biker_diyh_timer = (managers.player:team_upgrade_value("player", "biker_regen_health").seconds or 5)
		self._biker_regen_t = self._biker_regen_t or t + biker_diyh_timer
		if self._biker_regen_t <= t then
			self._biker_regen_t = t + biker_diyh_timer
			local cohesion_steps = managers.player:get_cohesion_stacks_as_treated()
			local heal = (managers.player:team_upgrade_value("player", "biker_regen_health").amount or 0) * cohesion_steps
			self:restore_health(heal, true, not managers.player:has_category_upgrade("player","biker_causer_of_regen"))
			managers.hud:start_cooldown("dig_in_your_heels", biker_diyh_timer)
		end
	end

	--OFFYERROCKER'S MERC PERK DECK
	--[ [
		if managers.player:has_category_upgrade("player","kmerc_armored_hot") then
			local upgrade_data = managers.player:upgrade_value("player","kmerc_armored_hot")
			local interval = upgrade_data.interval
			local hot_percent = upgrade_data.hot_percent
			local warmup = upgrade_data.warmup
			if self:get_real_armor() > 0 then
				if not self:full_health() then
					local check_t = self._kmerc_upd_health_regen_timer or interval
					if check_t <= 0 then
						self._kmerc_upd_health_regen_timer = interval
						local max_armor = self:_max_armor()
						local hot_amount = max_armor * hot_percent
						
						self:restore_health(hot_amount,true,true)
					else
						self._kmerc_upd_health_regen_timer = check_t - dt
					end
				end
			else
				self._kmerc_upd_health_regen_timer = warmup + interval
			end
		end
		local max_invuln_duration = managers.player:get_temporary_property("kmerc_invuln",false)
		if max_invuln_duration then
			local invuln_duration_left = managers.player._temporary_properties._properties.kmerc_invuln[2] - Application:time()
			
			managers.hud:set_player_custom_radial({
				total = 1,
				current = invuln_duration_left / max_invuln_duration
			})
		end
	--]]
end

function PlayerDamage:_check_bleed_out(can_activate_berserker, ignore_movement_state, ignore_reduce_revive, self_damage)
	if self_damage then
		can_activate_berserker = nil
	end

	if self._check_berserker_done then --Deals with swan song shenanigans.
		if self._can_survive_one_hit then
			self._can_survive_one_hit = false
			managers.hud:remove_skill("survive_one_hit")
		end
	end
	if self:get_real_health() == 0 and not self._check_berserker_done then --If you would be in bleedout but you dont want to, then don't.
		if self._can_survive_one_hit then
			if not self_damage then
				self:change_health(0.1)
				self:restore_armor(tweak_data.upgrades.values.survive_one_hit_armor[1])
			end
			self._can_survive_one_hit = false
			managers.hud:remove_skill("survive_one_hit")
		else
			--self._can_survive_one_hit = managers.player:has_category_upgrade("player", "survive_one_hit")
		end
		if managers.player:has_category_upgrade("player", "buildup_meter") and managers.player._buildup_meter then
			local pm = managers.player
			local groupai = managers.groupai and managers.groupai:state()
			local additional_players = ((groupai and math.min((groupai:num_alive_criminals() or 1) - 1, 3)) or 0) * tweak_data.upgrades.socio_affinity_bonus_steps
			local combo_t_mod = (pm:has_category_upgrade("player", "buildup_meter_zack") and pm:upgrade_value("player", "buildup_meter_zack", 0).combo_t_mod) or 0
			local combo_t = pm:upgrade_value("player", "buildup_meter", 0).combo_t + additional_players + combo_t_mod
			if managers.player:has_category_upgrade("player", "buildup_meter_earl") then
				pm._buildup_meter_t = 0
				pm._buildup_meter = 0
				managers.hud:start_buff("sociopath", managers.player._buildup_meter_t)
				managers.hud:set_stacks("sociopath", managers.player._buildup_meter)
			else
				local incap_decay = managers.player:upgrade_value("player", "buildup_meter", 0).incap_decay
				pm._buildup_meter_t = combo_t
				pm._buildup_meter = math.max(0, managers.player._buildup_meter - incap_decay)
				managers.hud:start_buff("sociopath", managers.player._buildup_meter_t)
				managers.hud:set_stacks("sociopath", managers.player._buildup_meter)
			end
		end
	end

	if self:get_real_health() == 0 and not self._check_berserker_done then
		if self._unit:movement():zipline_unit() then
			self._bleed_out_blocked_by_zipline = true

			return
		end

		if not ignore_movement_state and self._unit:movement():current_state():bleed_out_blocked() then
			self._bleed_out_blocked_by_movement_state = true

			return
		end

		if managers.player:has_activate_temporary_upgrade("temporary", "copr_ability") and managers.player:has_category_upgrade("player", "copr_out_of_health_move_slow") then
			return
		end

		local time = Application:time()

		if not self._block_medkit_auto_revive and not ignore_reduce_revive and time > (self._uppers_elapsed or 0) then
			local auto_recovery_kit = FirstAidKitBase.GetFirstAidKit(self._unit:position())

			if auto_recovery_kit then
				auto_recovery_kit:take(self._unit)
				self._unit:sound():play("pickup_fak_skill")

				self._uppers_elapsed = time + self._UPPERS_COOLDOWN
				
				--Uppers CD buff tracker
				managers.hud:start_buff("uppers", self._UPPERS_COOLDOWN)

				return
			end
		end

		if can_activate_berserker and not self._check_berserker_done then
			local has_berserker_skill = managers.player:has_category_upgrade("temporary", "berserker_damage_multiplier")

			if has_berserker_skill and not self._disable_next_swansong then
				managers.hud:set_teammate_condition(HUDManager.PLAYER_PANEL, "mugshot_swansong", managers.localization:text("debug_mugshot_downed"))
				managers.player:activate_temporary_upgrade("temporary", "berserker_damage_multiplier")

				self._current_state = nil
				self._check_berserker_done = true

				if alive(self._interaction:active_unit()) and not self._interaction:active_unit():interaction():can_interact(self._unit) then
					self._unit:movement():interupt_interact()
				end

				self._listener_holder:call("on_enter_swansong")
			end

			self._disable_next_swansong = nil
		end

		self._hurt_value = 0.2
		self._damage_to_hot_stack = {}
		self._hot_decay_t = nil
		self._hot_next_heal_t = nil
		managers.hud:set_stacks(self._hot_type, #self._damage_to_hot_stack)
		managers.hud:start_buff(self._hot_type, 0)

		managers.environment_controller:set_downed_value(0)
		SoundDevice:set_rtpc("downed_state_progression", 0)

		if not self._check_berserker_done or not can_activate_berserker then
			if not ignore_reduce_revive then
				self._revives = Application:digest_value(Application:digest_value(self._revives, false) - 1, true)

				self:_send_set_revives()
			end

			self._check_berserker_done = nil

			managers.environment_controller:set_last_life(Application:digest_value(self._revives, false) <= 1)

			if Application:digest_value(self._revives, false) == 0 then
				self._down_time = 0
			end

			self._bleed_out = true
			self._current_state = nil

			managers.player:set_player_state("bleed_out")

			self._critical_state_heart_loop_instance = self._unit:sound():play("critical_state_heart_loop")
			self._slomo_sound_instance = self._unit:sound():play("downed_slomo_fx")
			self._bleed_out_health = Application:digest_value(tweak_data.player.damage.BLEED_OUT_HEALTH_INIT * managers.player:upgrade_value("player", "bleed_out_health_multiplier", 1), true)

			self:_drop_blood_sample()
			self:on_downed()
		end
	elseif not self._said_hurt and self:get_real_health() / self:_max_health() < 0.2 then
		self._said_hurt = true

		PlayerStandard.say_line(self, "g80x_plu")
	end
end

--Before you ask "where is this being called????" you can check the reasoning in "lua/sc/entry.lua"
function PlayerDamage:_res_calc_armor_damage(attack_data)
	--OFFYERROCKER'S MERC PERK DECK
	--[ [
		if managers.player:get_temporary_property("kmerc_invuln") then
			return 0
		end
	--]]

	local health_subtracted = 0

	local attacker_unit = attack_data.attacker_unit
	local self_damage = attacker_unit and alive(attacker_unit) and attacker_unit == self._unit

	if self:get_real_armor() > 0 then
		health_subtracted = self:get_real_armor()

		self:change_armor(-attack_data.damage)
		self:biker_lose_stacks_on_damage(attack_data.damage, tweak_data.upgrades.biker_damage_weighs_for_stack_loss.armour or 1)

		health_subtracted = health_subtracted - self:get_real_armor()

		self:_damage_screen()
		SoundDevice:set_rtpc("shield_status", self:armor_ratio() * 100)
		self:_send_set_armor()

		--Starts biker regen when there is missing armor. 
		if self._biker_armor_regen_t == 0.0 and managers.player:has_category_upgrade("player", "biker_armor_regen") then
			self._biker_armor_regen_t = managers.player:upgrade_value("player", "biker_armor_regen")[2]
		end

		local pm = managers.player

		if self:get_real_armor() <= 0 then
			if not self_damage and not self._ally_attack then
				if not self._armor_broken then
					self._armor_broken = true --notifies ex-pres when armor has broken to get around dumb interaction with bullseye (but only if the last shot taken was not friendly fire).
					if pm:has_category_upgrade("player", "scaling_armor_break_grace") then
						local t = pm:player_timer():time()
						local base_armor = tweak_data.player.damage.ARMOR_INIT + pm:body_armor_value("armor")
						local armor_break_grace = (math.floor(base_armor/pm:upgrade_value("player", "scaling_armor_break_grace", 1).armor_steps) * pm:upgrade_value("player", "scaling_armor_break_grace", 0).grace_mod) or 0
						self._next_allowed_dmg_t = Application:digest_value(t + (self._dmg_interval + armor_break_grace), true)
					end
					if attack_data.attacker_unit then
						if pm:has_category_upgrade("player", "dodge_ricochet_bullets") then
							self:_mrwick_ricochet_bullets(attack_data, true)
						end
					end
				end
			end
			self._unit:sound():play("player_armor_gone_stinger")

			if attack_data.armor_piercing then
				self._unit:sound():play("player_sniper_hit_armor_gone")
			end

			self:_start_regen_on_the_side(pm:upgrade_value("player", "passive_always_regen_armor", 0))

			if pm:has_inactivate_temporary_upgrade("temporary", "armor_break_invulnerable") then
				pm:activate_temporary_upgrade("temporary", "armor_break_invulnerable")

				self._can_take_dmg_timer = pm:temporary_upgrade_value("temporary", "armor_break_invulnerable", 0)
			end
		end
	end

	local player_inv = self._unit.inventory and self._unit:inventory()
	local eq_weap = player_inv and player_inv.equipped_unit and player_inv:equipped_unit()
	local weap_base = eq_weap and eq_weap.base and eq_weap:base()

	if weap_base and weap_base._descope_on_dmg then
		self._unit:movement():current_state()._d_scope_t = 0.35
	end

	managers.hud:damage_taken()

	return health_subtracted
end

--Whether the player can proc Sneaky Bastard.
function PlayerDamage:can_dodge_heal()
	if self._can_dodge_heal then
		self._can_dodge_heal = nil
		return true
	end

	return nil
end

function PlayerDamage:tick_biker_armor_regen(amount)
	if math.round(self:get_real_armor()) == math.round(self:_max_armor()) then --End biker regen when armor returns. Also FLOATING POINT ERRORS?
		self._biker_armor_regen_t = 0.0
		return
	end

	self._biker_armor_regen_t = self._biker_armor_regen_t - amount
	if self._biker_armor_regen_t <= 0.0 then
		self:restore_armor(managers.player:upgrade_value("player", "biker_armor_regen")[1])
		self._biker_armor_regen_t = self._biker_armor_regen_t + managers.player:upgrade_value("player", "biker_armor_regen")[2]
	end
end

--Adds special case for infinite messiah.
function PlayerDamage:consume_messiah_charge()
	if managers.player:has_category_upgrade("player", "infinite_messiah") then
		return true
	elseif self:got_messiah_charges() then
		self._messiah_charges = self._messiah_charges - 1
		return true
	end

	return false
end

--Applies custody penalties to players on spawn in.
function PlayerDamage:exit_custody(down_timer)
	self._revives = Application:digest_value(tweak_data.player.damage.CUSTODY_LIVES, true)
	self._down_time = down_timer
	self._messiah_charges = managers.player:upgrade_value("player", "pistol_revive_from_bleed_out", 0)
	managers.player:refill_messiah_charges()

	managers.player:set_damage_absorption(
		"down_absorption",
		managers.player:upgrade_value("player", "damage_absorption_low_revives", 0) * self:get_missing_revives()
	)
	managers.hud:set_player_health({
		current = self:get_real_health(),
		total = self:_max_health(),
		revives = Application:digest_value(self._revives, false)
	})
end

--Restores one life. Used by Enduring.
function PlayerDamage:add_revive()
	self._revives = Application:digest_value(math.min(self._lives_init + managers.player:upgrade_value("player", "additional_lives", 0), Application:digest_value(self._revives, false) + 1), true)
	self._revive_health_i = math.max(self._revive_health_i - 1, 1)
	
	self:_send_set_revives()
	
	managers.environment_controller:set_last_life(Application:digest_value(self._revives, false) <= 1)
	managers.player:set_damage_absorption(
		"down_absorption",
		managers.player:upgrade_value("player", "damage_absorption_low_revives", 0) * self:get_missing_revives()
	)
end

--Make Ex-Pres only consume stored health that actually goes to healing.
--Also makes healing reduction work as expected.
function PlayerDamage:consume_armor_stored_health(amount)
	if self._armor_stored_health and not self._dead and not self._bleed_out and not self._check_berserker_done then
		local old_health = self:get_real_health()
		self:change_health(self._armor_stored_health * self._healing_reduction)
		local new_health = self:get_real_health()
		if self._healing_reduction ~= 0 then
			self._armor_stored_health = self._armor_stored_health - ((new_health - old_health) / self._healing_reduction)
		else
			self._armor_stored_health = 0
		end
	end

	self:update_armor_stored_health()
end

--Lets hitman piggy bank off of ex-pres UI elements.
local max_armor_stored_health_orig = PlayerDamage.max_armor_stored_health
function PlayerDamage:max_armor_stored_health()
	if managers.player:has_category_upgrade("player", "store_temp_health") then
		return managers.player:upgrade_value("player", "store_temp_health")[1]
	else
		return max_armor_stored_health_orig(self)
	end
end

--Turns stored health from hitman into temporary health.
function PlayerDamage:consume_temp_stored_health()
	if self._armor_stored_health and not self._dead and not self._bleed_out and not self._check_berserker_done then
		self._next_temp_health_decay_t = Application:time() + 1
		self._armor_stored_health = math.min(self._armor_stored_health * self._max_health_reduction + self._temp_health, tweak_data.upgrades.temp_health_max * self._max_health_reduction) - self._temp_health
		self._health_without_temp = self:get_real_health() - self._temp_health
		self:_change_temp_health(self._armor_stored_health)
		local max_health = self:_max_health()
		self._health = Application:digest_value(math.clamp(self._health_without_temp + self._temp_health, 0, max_health), true)
		self:_send_set_health()
		self:_set_health_effect()
		managers.hud:set_player_health({
			current = self:get_real_health(),
			total = self:_max_health(),
			revives = Application:digest_value(self._revives, false)
		})
		self:clear_armor_stored_health()
	end
end

--Generic function for changing the amount of health to be treated as temp health.
function PlayerDamage:_change_temp_health(amount)
	self._temp_health = math.max(self._temp_health + amount, 0)
	self:_check_update_max_health()
	managers.hud:set_teammate_delayed_damage(HUDManager.PLAYER_PANEL, self._temp_health)
end

--Returns whether or not the player has temporary health.
function PlayerDamage:has_temp_health()
	return self._temp_health > 0
end

--Changes to the core health system are moslty done to support temp health.
--Original method for getting max health. Is overwritten to support temp health, but certain cases (mostly involving healing) require the old code.
function PlayerDamage:_max_health_orig()
	local max_health = self:_raw_max_health()

	if managers.player:has_category_upgrade("player", "armor_to_health_conversion") then
		local max_armor = self:_raw_max_armor()
		local conversion_factor = managers.player:upgrade_value("player", "armor_to_health_conversion") * 0.01
		max_health = max_health + max_armor * conversion_factor
	end

	return max_health
end

--Makes modifications to handle temporary HP properly.
function PlayerDamage:set_health(health)
	self:_check_update_max_health()

	local prev_health = self._health and Application:digest_value(self._health, false) or health

	--Add temp hp to max health.
	local max_health = self:_max_health_orig() * self._max_health_reduction + self._temp_health
	health = math.clamp(health, 0, max_health) --Removed useless floor before clamp.

	if health < prev_health and self._temp_health > 0 then --Reduce temp health if health was reduced.
		self:_change_temp_health(health - prev_health)
	end

	self._health_without_temp = health - self._temp_health --Keep this updated to ensure that _max_health() remains accurate.
	self._health = Application:digest_value(health, true)

	self:_send_set_health()
	self:_set_health_effect()

	if self._said_hurt and self:get_real_health() / self:_max_health() > 0.2 then
		self._said_hurt = false
	end

	if self:health_ratio() < 0.3 then
		self._heartbeat_start_t = TimerManager:game():time()
		self._heartbeat_t = self._heartbeat_start_t + tweak_data.vr.heartbeat_time
	end

	managers.hud:set_player_health({
		current = self:get_real_health(),
		total = self:_max_health(),
		revives = Application:digest_value(self._revives, false)
	})

	return prev_health ~= Application:digest_value(self._health, false)
end

--Use old max health function to ignore temporary HP for % healing.
function PlayerDamage:restore_health(health_restored, is_static, chk_health_ratio)
	if chk_health_ratio and managers.player:is_damage_health_ratio_active(self:health_ratio()) and not self:is_downed() then
		return false
	end

	if is_static then
		return self:change_health(health_restored * self._healing_reduction)
	else
		local max_health = self:_max_health_orig() --Just use the original function.

		return self:change_health(max_health * health_restored * self._healing_reduction)
	end
end

--Hack to let temp hp go above normal hp, mostly important for displaying properly in the HUD.
function PlayerDamage:_max_health()
	return math.max(self:_max_health_orig(), self._temp_health + self._health_without_temp) 
end

-- Added a Leech-specific part at the end to store any gained ammo while the Leech is under the effects of Ampoule.
-- Needed to overwrite the whole function because the actual restored value is only implied from local variables.
Hooks:OverrideFunction(PlayerDamage, "restore_armor", function (self, armor_restored)
	if self._dead or self._bleed_out or self._check_berserker_done then
		return
	end

	local max_armor = self:_max_armor()
	local armor = self:get_real_armor()
	local new_armor = math.min(armor + armor_restored, max_armor)

	self:set_armor(new_armor)
	self:_send_set_armor()

	if self._unit:sound() and new_armor ~= armor and new_armor == max_armor then
		self._unit:sound():play("shield_full_indicator")
	end

	if managers.player:has_activate_temporary_upgrade("temporary", "copr_ability") then
		self:add_stored_armor(new_armor - armor)
	end
end)

-- For Leech: adds to the stored armour value, to be regained when the ampoule's effects are over.
function PlayerDamage:add_stored_armor(amount)
	self._leech_stored_armor = math.min(self._leech_stored_armor + amount, self:_max_armor())

	if managers.hud and not self._check_berserker_done then
		local stored_armor_ratio = self._leech_stored_armor / self:_max_armor()

		-- Probably fine to reuse this, as I don't intend to have both Hitman-like storage AND Leech-like storage on the same character.
		managers.hud:set_stored_health(stored_armor_ratio)
	end
end

-- For Leech: clears the stored armour.
function PlayerDamage:clear_stored_armor()
	self._leech_stored_armor = 0

	if managers.hud then
		managers.hud:set_stored_health(0)
	end
end


-- For Leech: manages the HUD to show the stored armour value.
function PlayerDamage:update_stored_armor()
	if managers.hud then
		local max_armour = self:_max_armor()

		managers.hud:set_stored_health_max(1)

		if self._leech_stored_armor then
			self._leech_stored_armor = math.min(self._leech_stored_armor, self:_max_armor())
			local stored_health_ratio = self._leech_stored_armor / max_armour

			if self._leech_stored_armor == 0 then
				managers.hud:set_stored_health_max(0)
			else
				managers.hud:set_stored_health(stored_health_ratio)
			end
		end
	end
end


-- For Leech: transfers all the stored armour into actual armour.
function PlayerDamage:consume_stored_armor()
	if self._leech_stored_armor and not self._dead and not self._bleed_out and not self._check_berserker_done then
		self:change_armor(self._leech_stored_armor)
	end

	self:clear_stored_armor()
	self:update_stored_armor()
end

--New trigger for ex-pres. Now occurs when armor regen kicks in any time after armor has been broken. Ignores partial regen from stuff like Bullseye.
--Also includes trigger for Hitman dodge regen bonus.
Hooks:PreHook(PlayerDamage, "_regenerate_armor", "ResTriggerExPres", function(self, no_sound)
	if self._armor_broken then
		if managers.player:has_category_upgrade("player", "armor_health_store_amount") then
			self:consume_armor_stored_health()
		end
		self._armor_broken = nil
	end
	self:fill_dodge_meter(managers.player:upgrade_value("player", "armor_regen_dodge", 0) * (self._dodge_points or 0))
end)

-- Instead of using max health percentage, it now uses fix HP values for the segments.
Hooks:OverrideFunction(PlayerDamage, "copr_update_attack_data", function(self, attack_data)
	if managers.player:has_activate_temporary_upgrade("temporary", "copr_ability") then
		local static_damage_segment_size = managers.player:upgrade_value_nil("player", "copr_static_damage_ratio")

		if static_damage_segment_size and attack_data.damage > 0 then
			local high_damage_tweak = tweak_data.upgrades.copr_high_damage_multiplier
			local damage_multiplier = high_damage_tweak[1] <= attack_data.damage and high_damage_tweak[2] or 1
			attack_data.damage = static_damage_segment_size * damage_multiplier
		end
	end
end)

--Remove old ex-pres stuff.
function PlayerDamage:set_armor(armor)
	if self._armor_change_blocked then
		return
	end

	self:_check_update_max_armor()

	armor = math.clamp(armor, 0, self:_max_armor())

	if self._armor then
		local current_armor = self:get_real_armor()

		if current_armor ~= 0 and armor == 0 then
			self._can_dodge_heal = true
		end
		local bulletproof_aced = managers.player:has_category_upgrade("player", "armor_full_damage_absorb")
		local missing_armor = math.round((self:_max_armor() - armor) * 10)
		if bulletproof_aced and (math.round(armor * 10) >= math.round(self:_max_armor() * 10) * managers.player:upgrade_value("player", "armor_full_damage_absorb", 0)[2]) and 
		(missing_armor < (managers.player:upgrade_value("player", "armor_full_damage_absorb", 0)[3] * 10)) then --mmmmm floating point errors
			local pm = managers.player
			local base_armor = tweak_data.player.damage.ARMOR_INIT + pm:body_armor_value("armor")
			managers.player:set_damage_absorption(
				"full_armor_absorption",
				managers.player:upgrade_value("player", "armor_full_damage_absorb", 0)[1] * base_armor
			)
		else
			managers.player:set_damage_absorption(
				"full_armor_absorption",
				0
			)
		end

		if current_armor ~= 0 and armor == 0 and self._dire_need then
			local function clbk()
				return self:is_regenerating_armor()
			end

			managers.player:add_coroutine(PlayerAction.DireNeed, PlayerAction.DireNeed, clbk, managers.player:upgrade_value("player", "armor_depleted_stagger_shot", 0))
		end
	end

	self._armor = Application:digest_value(armor, true)
	
	if WFHud then
		managers.hud:set_player_armor({
			current = self:get_real_armor(),
			total = self:_max_armor()
		})
	end
end

--[[
--For people like SC that enjoy being blinded when taking damage
if restoration and restoration.Options:GetValue("OTHER/RestoreHitFlash") then
	local _hit_direction_actual = PlayerDamage._hit_direction
	function PlayerDamage:_hit_direction(position_vector, ...)
		if position_vector then
			local dir = (self._unit:camera():position() - position_vector):normalized()
			local infront = math.dot(self._unit:camera():forward(), dir)
			if infront < -0.9 then
				managers.environment_controller:hit_feedback_front()
			elseif infront > 0.9 then
				managers.environment_controller:hit_feedback_back()
			else
				local polar = self._unit:camera():forward():to_polar_with_reference(-dir, Vector3(0, 0, 1))
				local direction = Vector3(polar.spin, polar.pitch, 0):normalized()
				if math.abs(direction.x) > math.abs(direction.y) then
					if 0 > direction.x then
						managers.environment_controller:hit_feedback_left()
					else
						managers.environment_controller:hit_feedback_right()
					end
				elseif 0 > direction.y then
					managers.environment_controller:hit_feedback_up()
				else
					managers.environment_controller:hit_feedback_down()
				end
			end
		end
		return _hit_direction_actual(self, position_vector, ...)
	end
end
]]--

function PlayerDamage:play_whizby(position)
	self._unit:sound():play_whizby({
		position = position
	})
	local pm = managers.player
	local shake_armor_multiplier = pm:body_armor_value("damage_shake") * pm:upgrade_value("player", "damage_shake_multiplier", 1)
	self._unit:camera():play_shaker("whizby", 0.1 * shake_armor_multiplier)

	if not _G.IS_VR then
		managers.rumble:play("bullet_whizby")
	end
end

function PlayerDamage:_send_damage_drama(attack_data, health_subtracted)
	local dmg_percent = health_subtracted / self._HEALTH_INIT
	local attacker = attack_data.attacker_unit

	if not alive(attacker) or not attacker:movement() or attacker:id() == -1 then
		attacker = nil
	end

	local hit_offset_height = 150

	if attack_data.col_ray and attack_data.origin then
		local closest_point = mvec1

		math.point_on_line(attack_data.origin, attack_data.col_ray.position, self._unit:movement():m_head_pos(), closest_point)

		hit_offset_height = math.clamp(closest_point.z - self._unit:movement():m_pos().z, 0, 300)
	end

	self._unit:network():send("criminal_hurt", attacker or self._unit, math.clamp(math.ceil(dmg_percent * 100), 1, 100), hit_offset_height)

	if Network:is_server() then
		attacker = attack_data.attacker_unit

		if attacker and (not alive(attacker) or attacker.movement and not attacker:movement()) then
			attacker = nil
		end
		
		if attacker and alive(attacker) then
			managers.groupai:state():criminal_hurt_drama(self._unit, attacker, dmg_percent)
		end
	end

	if Network:is_client() then
		self._unit:network():send_to_host("damage_bullet", attacker, 1, 1, 1, 0, false)
	end
end

function PlayerDamage:stun_hit(attack_data)
	return
end

-- Remove red screen flash if player has temp HP active
Hooks:OverrideFunction(PlayerDamage, "_set_health_effect", function (self)
	if not self:has_temp_health() then
		local hp = self:get_real_health() / self:_max_health()

		math.clamp(hp, 0, 1)
		managers.environment_controller:set_health_effect_value(hp)
	end
end)

-- All this to change the false in restore_health to true to make the Leech healing not be percentage-based.
Hooks:OverrideFunction(PlayerDamage, "on_copr_heal_received", function(self, healer_unit, upgrade_level)
	local player_count = managers.player:count_copr_ability_players()

	if player_count > 0 then
		local max_health = self:_max_health()
		local copr_teammate_heal_count_multipliers = tweak_data.upgrades.copr_teammate_heal_count_multipliers or {}
		local player_multiplier = copr_teammate_heal_count_multipliers[player_count] or copr_teammate_heal_count_multipliers[#copr_teammate_heal_count_multipliers] or 1
		local upgrade_value = managers.player:upgrade_value_by_level("player", "copr_teammate_heal", upgrade_level)

		if upgrade_value and self:get_real_health() < max_health then
			self:restore_health(upgrade_value * player_multiplier, true, true)
		end
	end
end)

function PlayerDamage:_on_biker_revive_with_stacks()
	local stacks = managers.player:upgrade_value("player", "biker_stacks_on_revive", 0)
	if stacks and stacks > 0 then
		managers.player:update_cohesion_stacks_for_peers({
			amount = stacks,
			to_tend = nil
		}, {}, false)
	end
end

--- Causes the player to potentially lose Cohesion stacks from damage taken.
--- @param damage_taken number The amount of damage taken.
--- @param weight number A number to multiply the damage_taken number with. Used typically to distinguish between health and armour damage, with health damage counting as double. See biker_damage_weighs_for_stack_loss for what this means.
function PlayerDamage:biker_lose_stacks_on_damage(damage_taken, weight)
	if damage_taken <= 0 or not managers.player:has_team_category_upgrade("player", "biker_damage_to_lose") then
		return
	end

	self._biker_damage_taken = self._biker_damage_taken or 0
	local damage_bound = managers.player:team_upgrade_value("player", "biker_damage_to_lose", 10000)
	local cohesion_loss = 0

	self._biker_damage_taken = self._biker_damage_taken + damage_taken * weight * 10

	while self._biker_damage_taken > damage_bound do
		cohesion_loss = cohesion_loss + 1
		self._biker_damage_taken = self._biker_damage_taken - damage_bound
	end

	if cohesion_loss > 0 then
		local cohesion = managers.player:get_synced_cohesion_stacks(managers.network:session():local_peer():id())

		if not cohesion or not cohesion.amount then
			return
		end

		managers.player:update_cohesion_stacks_for_peers({
			amount = math.max(0,(cohesion.amount or cohesion_loss) - cohesion_loss),
			to_tend = nil
		}, {}, false)
	end
end

-- The only worthwhile addition is that damage_simple now has direct_health_damage in it.
function PlayerDamage:_update_delayed_damage(t, dt)
	local no_chunks = #self._delayed_damage.chunks == 0
	local time_for_tick = self._delayed_damage.next_tick and t < self._delayed_damage.next_tick

	if no_chunks or time_for_tick then
		return
	end

	self._delayed_damage.next_tick = t + 1

	local total_tick = 0
	local remaining_chunks = {}

	for _, damage_chunk in ipairs(self._delayed_damage.chunks) do
		total_tick = total_tick + damage_chunk.tick
		damage_chunk.remaining = damage_chunk.remaining - damage_chunk.tick

		if damage_chunk.remaining > self._delayed_damage.epsilon then
			table.insert(remaining_chunks, damage_chunk)
		end
	end

	self._delayed_damage.chunks = remaining_chunks

	if total_tick > 0 then
		self:damage_simple({
			variant = "delayed_tick",
			damage = total_tick,
			direct_health_damage = true
		})
	end

	local remaining_damage = self:remaining_delayed_damage()

	if remaining_damage == 0 then
		self._delayed_damage.next_tick = nil
	end

	managers.hud:set_teammate_delayed_damage(HUDManager.PLAYER_PANEL, remaining_damage)
end

-- Stoic: keeps track of and manages Stoic's delayed healing.
--
-- Almost literally one-to-one with the delayed damage function, just restores HP instead of doing damage.
-- I originally put this in the delayed damage chunks, but then decided against it for primarily HUD reasons.
-- Not only would it confuse the DoT display (if you had equal delayed healing and DoT, your healthbar would show nothing),
-- it could potentially confuse other HUDs that have specific expectations of the DoT when they receive it (for example, that it is positive).
-- Also doing negative damage would just be a mess.
function PlayerDamage:_update_delayed_healing(t, dt)
	local no_chunks = #self._delayed_healing.chunks == 0
	local time_for_tick = self._delayed_healing.next_tick and t < self._delayed_healing.next_tick

	if no_chunks or time_for_tick then
		return
	end

	self._delayed_healing.next_tick = t + 1

	local total_tick = 0
	local remaining_chunks = {}

	for _, damage_chunk in ipairs(self._delayed_healing.chunks) do
		total_tick = total_tick + damage_chunk.tick
		damage_chunk.remaining = damage_chunk.remaining - damage_chunk.tick

		if damage_chunk.remaining > self._delayed_healing.epsilon then
			table.insert(remaining_chunks, damage_chunk)
		end
	end

	self._delayed_healing.chunks = remaining_chunks
	local remaining_healing = self:remaining_delayed_healing()

	if #self._delayed_healing.chunks == #remaining_chunks then
		if managers.hud then
			managers.hud:start_buff("stoic", 1.0) -- TODO: change to Stoic
			managers.hud:set_stacks("stoic", math.floor(remaining_healing * 100) / 10) -- TODO: change to Stoic
		end
	end

	if total_tick > 0 then
		self:restore_health(total_tick, true)
	end

	if remaining_healing == 0 then
		self._delayed_healing.next_tick = nil
	end
end

-- Stoic: the function to use to add delayed healing to a player.
-- 
-- Same thoughts as with PlayerDamage:_update_delayed_healing(), see that.
function PlayerDamage:delay_healing(healing, seconds)
	local healing_chunk = {
		tick = healing / seconds,
		remaining = healing
	}

	if not self._delayed_healing.next_tick then
		self._delayed_healing.next_tick = TimerManager:game():time() + 1
	end

	table.insert(self._delayed_healing.chunks, healing_chunk)
end

-- Stoic: simply returns the healing that is yet to be given to the player.
-- 
-- Same thoughts as with PlayerDamage:_update_delayed_healing(), see that.
function PlayerDamage:remaining_delayed_healing()
	local remaining_healing = 0

	for _, healing_chunk in ipairs(self._delayed_healing.chunks) do
		remaining_healing = remaining_healing + healing_chunk.remaining
	end

	return remaining_healing
end

-- Stoic: ...clears the delayed healing. Should be self-explanatory.
-- 
-- Same thoughts as with PlayerDamage:_update_delayed_healing(), see that.
function PlayerDamage:clear_delayed_healing()
	local remaining_healing = self:remaining_delayed_healing()

	self._delayed_healing.chunks = {}
	self._delayed_healing.next_tick = nil

	return remaining_healing
end