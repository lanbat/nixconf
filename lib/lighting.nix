# lib/lighting.nix
#
# What lighting (modules/server/lighting.nix) gives Home Assistant: a "dark
# outside" sensor, an "activity" helper per approach routine, and the
# automations, generated from its settings. Pure: nothing here knows a light or
# a sensor; they all arrive in `cfg`.
#
# Entities (key_slug comes from `slug`):
#   binary_sensor.lighting_dark                   dark outside (sun elevation)
#   binary_sensor.lighting_<key>_active  someone at the entrance or in the hall
#   input_boolean.lighting_paused                 pauses every rule (off: running)
#   input_select.lighting_simulation              presence simulation: auto, on or off
#   binary_sensor.lighting_idle                   no presence sensor on for idleHours
#   binary_sensor.lighting_away                   everyone "where is" sensor reads away (optional)
#   binary_sensor.lighting_simulating             the simulation should be running
#   input_boolean.lighting_sim_lit_<room>         the simulation turned this room's lights on
#   input_boolean.lighting_manual_seen            pulsed when a light is switched by hand
{ lib }:

let
  inherit (builtins) toJSON;

  # As follow-me and the dashboard generator name entities: runs of anything but
  # a-z0-9 become one "_", none at the ends.
  slug =
    s:
    lib.concatStringsSep "_" (
      lib.filter (p: builtins.isString p && p != "") (builtins.split "[^a-z0-9]+" (lib.toLower s))
    );

  # A decision, as the steps that make it happen: always a logbook line, and the
  # steps themselves only when it is not a dry run. A dry run's line says what
  # lighting would do.
  act =
    {
      cfg,
      message,
      steps,
    }:
    [
      {
        action = "logbook.log";
        data = {
          name = "Lighting";
          message = if cfg.dryRun then "would ${message}" else message;
        };
      }
    ]
    ++ lib.optionals (!cfg.dryRun) steps;

  # Dark outside: the sun is below `sunBelow`. One sensor for every rule.
  dark = cfg: {
    name = "lighting dark";
    unique_id = "lighting_dark";
    state = "{{ (state_attr('sun.sun', 'elevation') | float(90)) < ${toString cfg.sunBelow} }}";
    availability = "{{ is_number(state_attr('sun.sun', 'elevation')) }}";
  };

  # Someone is at the entrance or in the hall: any approach or presence sensor
  # is on. Unknown and unavailable sensors are not "absent": with none of them
  # reporting, the sensor is unavailable and the off rule does not fire.
  active =
    key: rc:
    let
      sensors =
        rc.approach ++ rc.presence ++ lib.optional (hasNear rc) "binary_sensor.lighting_${slug key}_near";
    in
    {
      name = "lighting ${key} active";
      unique_id = "lighting_approach_${slug key}_active";
      state = ''
        {% set ns = namespace(on=false) %}
        {% for s in ${toJSON sensors} %}
          {% if states(s) == 'on' %}{% set ns.on = true %}{% endif %}
        {% endfor %}
        {{ ns.on }}
      '';
      availability = ''
        {% set ns = namespace(known=false) %}
        {% for s in ${toJSON sensors} %}
          {% if states(s) not in ['unknown', 'unavailable'] %}{% set ns.known = true %}{% endif %}
        {% endfor %}
        {{ ns.known }}
      '';
    };

  # Whether the routine has any source of "someone is near the house".
  hasNear = rc: rc.distance != [ ] || rc.trackers != [ ];

  # Someone outside is within nearMeters of the house: a distance sensor or a phone's GPS
  # distance to zone.home reads below it and nobody is inside, so being indoors (inside the radius) never
  # counts. Unavailable when no distance sensor reports.
  near = key: rc: {
    name = "lighting ${key} near";
    unique_id = "lighting_approach_${slug key}_near";
    state = ''
      {% set ns = namespace(near=false, inside=false) %}
      {% for s in ${toJSON rc.distance} %}
        {% if is_number(states(s)) and states(s) | float < ${toString rc.nearMeters} %}{% set ns.near = true %}{% endif %}
      {% endfor %}
      {% for t in ${toJSON rc.trackers} %}
        {% set d = distance(t, 'zone.home') %}
        {% if d is number and d * 1000 < ${toString rc.nearMeters} %}{% set ns.near = true %}{% endif %}
      {% endfor %}
      {% for s in ${toJSON rc.inside} %}
        {% if states(s) not in ['away', 'unknown', 'unavailable', '''] %}{% set ns.inside = true %}{% endif %}
      {% endfor %}
      {{ ns.near and not ns.inside }}
    '';
    availability = ''
      {% set ns = namespace(known=false) %}
      {% for s in ${toJSON rc.distance} %}
        {% if is_number(states(s)) %}{% set ns.known = true %}{% endif %}
      {% endfor %}
      {% for t in ${toJSON rc.trackers} %}
        {% if distance(t, 'zone.home') is number %}{% set ns.known = true %}{% endif %}
      {% endfor %}
      {{ ns.known }}
    '';
  };

  # No listed light is on.
  allOff =
    lights: "{{ expand(${toJSON lights}) | selectattr('state', 'eq', 'on') | list | count == 0 }}";

  # At least one listed light is on.
  anyOn =
    lights: "{{ expand(${toJSON lights}) | selectattr('state', 'eq', 'on') | list | count > 0 }}";

  notPaused = {
    condition = "state";
    entity_id = "input_boolean.lighting_paused";
    state = "off";
  };

  darkOn = {
    condition = "state";
    entity_id = "binary_sensor.lighting_dark";
    state = "on";
  };

  # The fairy lights (or any "on at dusk" routine) come on when it gets dark,
  # and again on a restart that happens after dark, so they never sit unlit all
  # night.
  duskOn =
    cfg: key: rc:
    let
      r = slug key;
    in
    {
      id = "lighting_dusk_${r}_on";
      alias = "Lighting: ${key} on at dusk";
      mode = "single";
      triggers = [
        {
          trigger = "state";
          entity_id = "binary_sensor.lighting_dark";
          from = "off";
          to = "on";
        }
        {
          trigger = "homeassistant";
          event = "start";
        }
      ];
      conditions = [
        notPaused
        darkOn
        {
          condition = "template";
          value_template = allOff rc.lights;
        }
      ];
      actions = act {
        inherit cfg;
        message = "turn on the ${key} lights (dark)";
        steps = [
          {
            action = "homeassistant.turn_on";
            target.entity_id = rc.lights;
          }
        ];
      };
    };

  duskOff =
    cfg: key: rc:
    let
      r = slug key;
    in
    {
      id = "lighting_dusk_${r}_off";
      alias = "Lighting: ${key} off in the early morning";
      mode = "single";
      triggers = [
        {
          trigger = "time";
          at = "${rc.offAt}:00";
        }
      ];
      conditions = [
        notPaused
        {
          condition = "template";
          value_template = anyOn rc.lights;
        }
      ];
      actions = act {
        inherit cfg;
        message = "turn off the ${key} lights (early morning)";
        steps = [
          {
            action = "homeassistant.turn_off";
            target.entity_id = rc.lights;
          }
        ];
      };
    };

  # A room's lights come on when one of its sensors reports someone in the dark:
  # the sensor turning on, it getting dark with someone already there, or a
  # restart. Lights that are already on are left alone.
  roomOn =
    cfg: key: rc:
    let
      r = slug key;
    in
    {
      id = "lighting_room_${r}_on";
      alias = "Lighting: ${key} lights on";
      mode = "single";
      triggers = [
        {
          trigger = "state";
          entity_id = rc.sensors;
          to = "on";
        }
        {
          trigger = "state";
          entity_id = "binary_sensor.lighting_dark";
          from = "off";
          to = "on";
        }
        {
          trigger = "homeassistant";
          event = "start";
        }
      ];
      conditions = [
        notPaused
        darkOn
        {
          condition = "template";
          value_template = anyOn rc.sensors;
        }
        {
          condition = "template";
          value_template = allOff rc.lights;
        }
      ];
      actions = act {
        inherit cfg;
        message = "turn on the ${key} lights (someone is there and it is dark)";
        steps = [
          {
            action = "homeassistant.turn_on";
            target.entity_id = rc.lights;
          }
        ];
      };
    };

  # They go off once every sensor has reported nobody for offAfterSeconds. A
  # sensor that is unknown or unavailable is not "nobody": only a real change to
  # off starts the wait.
  roomOff =
    cfg: key: rc:
    let
      r = slug key;
    in
    {
      id = "lighting_room_${r}_off";
      alias = "Lighting: ${key} lights off";
      mode = "single";
      triggers = [
        {
          trigger = "state";
          entity_id = rc.sensors;
          to = "off";
          for.seconds = rc.offAfterSeconds;
        }
      ];
      conditions = [
        notPaused
        {
          condition = "template";
          value_template = allOff rc.sensors;
        }
        {
          condition = "template";
          value_template = anyOn rc.lights;
        }
      ];
      actions = act {
        inherit cfg;
        message = "turn off the ${key} lights (nobody there)";
        steps = [
          {
            action = "homeassistant.turn_off";
            target.entity_id = rc.lights;
          }
        ];
      };
    };

  # The right hallway light comes on when someone approaches the entrance at
  # night.
  approachRightOn =
    cfg: key: rc:
    let
      r = slug key;
    in
    {
      id = "lighting_approach_${r}_right_on";
      alias = "Lighting: ${key} right light on";
      mode = "single";
      triggers = [
        {
          trigger = "state";
          entity_id = rc.approach;
          to = "on";
        }
      ];
      conditions = [
        notPaused
        darkOn
        {
          condition = "template";
          value_template = allOff rc.right;
        }
      ];
      actions = act {
        inherit cfg;
        message = "turn on the ${key} right light (someone is approaching)";
        steps = [
          {
            action = "homeassistant.turn_on";
            target.entity_id = rc.right;
          }
        ];
      };
    };

  # Someone outside comes within range at night: the porch and the hallway light
  # come on together. Someone already inside is excluded by the sensor, so only
  # the hall's presence rule below lights the hallway for them.
  approachNearOn =
    cfg: key: rc:
    let
      r = slug key;
      lights = rc.right ++ rc.left;
    in
    {
      id = "lighting_approach_${r}_near_on";
      alias = "Lighting: ${key} lights on (someone within ${toString rc.nearMeters} m)";
      mode = "single";
      triggers = [
        {
          trigger = "state";
          entity_id = "binary_sensor.lighting_${r}_near";
          to = "on";
        }
      ];
      conditions = [
        notPaused
        darkOn
        {
          condition = "template";
          value_template = allOff lights;
        }
      ];
      actions = act {
        inherit cfg;
        message = "turn on the ${key} lights (someone is within ${toString rc.nearMeters} m)";
        steps = [
          {
            action = "homeassistant.turn_on";
            target.entity_id = lights;
          }
        ];
      };
    };

  # The left hallway light comes on once presence is in the hall.
  approachLeftOn =
    cfg: key: rc:
    let
      r = slug key;
    in
    {
      id = "lighting_approach_${r}_left_on";
      alias = "Lighting: ${key} left light on";
      mode = "single";
      triggers = [
        {
          trigger = "state";
          entity_id = rc.presence;
          to = "on";
        }
      ];
      conditions = [
        notPaused
        darkOn
        {
          condition = "template";
          value_template = allOff rc.left;
        }
      ];
      actions = act {
        inherit cfg;
        message = "turn on the ${key} left light (someone is in the hall)";
        steps = [
          {
            action = "homeassistant.turn_on";
            target.entity_id = rc.left;
          }
        ];
      };
    };

  # Both lights off once nobody has been at the entrance or in the hall for a
  # while.
  approachOff =
    cfg: key: rc:
    let
      r = slug key;
      lights = rc.right ++ rc.left;
    in
    {
      id = "lighting_approach_${r}_off";
      alias = "Lighting: ${key} lights off";
      mode = "single";
      triggers = [
        {
          trigger = "state";
          entity_id = "binary_sensor.lighting_${r}_active";
          from = "on";
          to = "off";
          for.seconds = rc.offAfterSeconds;
        }
      ];
      conditions = [
        notPaused
        {
          condition = "template";
          value_template = anyOn lights;
        }
      ];
      actions = act {
        inherit cfg;
        message = "turn off the ${key} lights (nobody there)";
        steps = [
          {
            action = "homeassistant.turn_off";
            target.entity_id = lights;
          }
        ];
      };
    };

  # ---- Presence simulation -------------------------------------------------
  #
  # While everyone is away, the listed rooms' lights come on and go off in a
  # random evening pattern. The simulation only ever turns off lights it turned
  # on itself (a marker per room), and only acts while
  # binary_sensor.lighting_simulating is on.

  simMode = "input_select.lighting_simulation";
  simMarker = key: "input_boolean.lighting_sim_lit_${slug key}";

  # A light switched by hand (below) pulses this helper on for a few seconds, so
  # it counts like a presence sensor going on.
  manualSeen = "input_boolean.lighting_manual_seen";

  # Every light the module switches: those of the simulation, the rooms and the
  # approach routines. One of them changing without the module, another
  # automation or a person's app doing it was switched by hand.
  watchedLights =
    cfg:
    lib.unique (
      lib.concatMap (rc: rc.lights) (lib.attrValues cfg.simulate.rooms)
      ++ lib.concatMap (rc: rc.lights) (lib.attrValues cfg.rooms)
      ++ lib.concatMap (rc: rc.right ++ rc.left) (lib.attrValues cfg.approach)
    );

  watchManual = cfg: cfg.simulate.manualSwitching && watchedLights cfg != [ ];

  # Every sensor that says someone is in a room or at the entrance: those of the
  # rooms and approach routines, the simulation's own `sensors`, and a light
  # switched by hand.
  presenceSensors =
    cfg:
    lib.unique (
      lib.concatMap (rc: rc.sensors) (lib.attrValues cfg.rooms)
      ++ lib.concatMap (rc: rc.approach ++ rc.presence) (lib.attrValues cfg.approach)
      ++ cfg.simulate.sensors
      ++ lib.optional (watchManual cfg) manualSeen
    );

  # Nobody has been seen: no presence sensor is on, at least one reports, and it
  # has stayed that way for `idleHours`. Any sensor turning on switches this off
  # at once, which suspends the simulation. A sensor that is unknown or
  # unavailable is ignored, so one dead sensor neither blocks nor starts it, and
  # with none reporting it is not idle.
  idle = cfg: {
    name = "lighting idle";
    unique_id = "lighting_idle";
    state = ''
      {% set ns = namespace(on=false, known=false) %}
      {% for s in ${toJSON (presenceSensors cfg)} %}
        {% if states(s) == 'on' %}{% set ns.on = true %}{% endif %}
        {% if states(s) not in ['unknown', 'unavailable'] %}{% set ns.known = true %}{% endif %}
      {% endfor %}
      {{ ns.known and not ns.on }}
    '';
    delay_on.hours = cfg.simulate.idleHours;
  };

  # Optional extra requirement: every "where is" sensor reads "away". Unknown and
  # unavailable are not "away".
  away = sim: {
    name = "lighting away";
    unique_id = "lighting_away";
    state = ''
      {% set ns = namespace(away=true) %}
      {% for s in ${toJSON sim.people} %}
        {% if states(s) != 'away' %}{% set ns.away = false %}{% endif %}
      {% endfor %}
      {{ ns.away }}
    '';
  };

  # Whether the lights should be simulating now: forced on, or automatic with no
  # presence sensor on for idleHours (and, when `people` are listed, all of them
  # away). With no presence sensor to watch, only the manual `on` mode runs it.
  simulating =
    cfg:
    let
      sim = cfg.simulate;
      auto =
        if presenceSensors cfg == [ ] then
          "false"
        else
          lib.concatStringsSep " and " (
            [ "is_state('binary_sensor.lighting_idle', 'on')" ]
            ++ lib.optional (sim.people != [ ]) "is_state('binary_sensor.lighting_away', 'on')"
          );
    in
    {
      name = "lighting simulating";
      unique_id = "lighting_simulating";
      state = "{{ is_state('${simMode}', 'on') or (is_state('${simMode}', 'auto') and ${auto}) }}";
    };

  # A watched light went on or off with no automation and no person's app behind
  # it: a wall switch, a button, a hand on the bulb. Home Assistant gives such a
  # change a context with neither a parent (an automation or script) nor a user
  # (the app, the dashboard, a voice command), so remote control never counts.
  # Changes right after the simulation's own (a device echoing the command with
  # a fresh context) are ignored, and so is a light coming back from unavailable.
  # The helper is pulsed, so the idle sensor starts its wait again afterwards.
  simManual = cfg: {
    id = "lighting_sim_manual_seen";
    alias = "Lighting: a light switched by hand counts as someone home";
    mode = "restart";
    triggers = [
      {
        trigger = "state";
        entity_id = watchedLights cfg;
      }
    ];
    conditions = [
      {
        condition = "template";
        value_template = ''
          {% set ns = namespace(recent=false) %}
          {% for m in ${toJSON (lib.mapAttrsToList (k: _: simMarker k) cfg.simulate.rooms)} %}
            {% if (now() - states[m].last_changed).total_seconds() < 60 %}{% set ns.recent = true %}{% endif %}
          {% endfor %}
          {{ trigger.from_state is not none
             and trigger.to_state is not none
             and trigger.from_state.state in ['on', 'off']
             and trigger.to_state.state in ['on', 'off']
             and trigger.from_state.state != trigger.to_state.state
             and trigger.to_state.context.parent_id is none
             and trigger.to_state.context.user_id is none
             and not ns.recent }}
        '';
      }
    ];
    actions = [
      {
        action = "logbook.log";
        data = {
          name = "Lighting";
          message = "{{ trigger.to_state.name }} was switched by hand: someone is home";
        };
      }
      {
        action = "input_boolean.turn_on";
        target.entity_id = manualSeen;
      }
      { delay.seconds = 10; }
      {
        action = "input_boolean.turn_off";
        target.entity_id = manualSeen;
      }
    ];
  };

  stillSimulating = {
    condition = "state";
    entity_id = "binary_sensor.lighting_simulating";
    state = "on";
  };

  # A random whole number of minutes from a to b, as a delay.
  randomDelay = a: b: {
    delay.minutes = "{{ range(${toString a}, ${toString (b + 1)}) | random }}";
  };

  # One room's evening: after a random start, each stint turns the lights on for
  # a random time, with a random pause between stints. A stint starts only
  # inside the room's window, and only while still simulating.
  simRun =
    cfg: key: rc:
    let
      r = slug key;
      sim = cfg.simulate;
      marker = simMarker key;
      inWindow = {
        condition = "time";
        after = "${rc.from}:00";
        before = "${rc.until}:00";
      };
      markerIs = state: {
        condition = "state";
        entity_id = marker;
        inherit state;
      };
      stint = [
        stillSimulating
        inWindow
      ]
      ++ act {
        inherit cfg;
        message = "simulate someone in ${key} (lights on)";
        steps = [
          {
            action = "homeassistant.turn_on";
            target.entity_id = rc.lights;
          }
          {
            action = "input_boolean.turn_on";
            target.entity_id = marker;
          }
        ];
      }
      ++ [ (randomDelay rc.minMinutes rc.maxMinutes) ]
      # Live, only switch off what the simulation switched on and nothing has
      # switched off since (the stop rules clear the marker).
      ++ lib.optional (!cfg.dryRun) (markerIs "on")
      ++ act {
        inherit cfg;
        message = "simulate someone in ${key} (lights off)";
        steps = [
          {
            action = "homeassistant.turn_off";
            target.entity_id = rc.lights;
          }
          {
            action = "input_boolean.turn_off";
            target.entity_id = marker;
          }
        ];
      }
      ++ [ (randomDelay 10 40) ];
    in
    {
      id = "lighting_sim_${r}_run";
      alias = "Lighting: simulate someone in ${key}";
      mode = "single";
      triggers = [
        {
          trigger = "time";
          at = "${rc.from}:00";
        }
        {
          trigger = "state";
          entity_id = "binary_sensor.lighting_simulating";
          from = "off";
          to = "on";
        }
        {
          trigger = "state";
          entity_id = "binary_sensor.lighting_dark";
          from = "off";
          to = "on";
        }
        {
          trigger = "homeassistant";
          event = "start";
        }
      ];
      conditions = [
        notPaused
        stillSimulating
        darkOn
        inWindow
        (markerIs "off")
      ];
      actions = [
        (randomDelay 0 sim.startJitterMinutes)
        {
          repeat = {
            count = rc.stints;
            sequence = stint;
          };
        }
      ];
    };

  # The room's simulated lights off: when the simulation stops, at the end of
  # the room's window and at lightsOutBy, and on a restart (which also loses any
  # stint's timer). Only if the simulation switched them on.
  simStop =
    cfg: key: rc:
    let
      r = slug key;
      marker = simMarker key;
    in
    {
      id = "lighting_sim_${r}_off";
      alias = "Lighting: end the simulation in ${key}";
      mode = "single";
      triggers = [
        {
          trigger = "state";
          entity_id = "binary_sensor.lighting_simulating";
          from = "on";
          to = "off";
        }
        {
          trigger = "time";
          at = "${rc.until}:00";
        }
        {
          trigger = "time";
          at = "${cfg.simulate.lightsOutBy}:00";
        }
        {
          trigger = "homeassistant";
          event = "start";
        }
      ];
      conditions = [
        {
          condition = "state";
          entity_id = marker;
          state = "on";
        }
      ];
      actions = act {
        inherit cfg;
        message = "turn off the simulated ${key} lights";
        steps = [
          {
            action = "homeassistant.turn_off";
            target.entity_id = rc.lights;
          }
          {
            action = "input_boolean.turn_off";
            target.entity_id = marker;
          }
        ];
      };
    };

  mkLighting =
    { cfg }:
    let
      approachKeys = lib.filterAttrs (
        _: rc: rc.approach != [ ] || rc.presence != [ ] || hasNear rc
      ) cfg.approach;
      simRooms = cfg.simulate.rooms;
      simulate = simRooms != { };
    in
    {
      input_boolean = {
        lighting_paused = {
          name = "Pause lighting";
          icon = "mdi:pause-circle-outline";
        };
      }
      // lib.optionalAttrs (simulate && watchManual cfg) {
        lighting_manual_seen = {
          name = "Lighting: a light was switched by hand";
          icon = "mdi:light-switch";
        };
      }
      // lib.mapAttrs' (k: _: {
        name = "lighting_sim_lit_${slug k}";
        value = {
          name = "Lighting simulation lit ${k}";
          icon = "mdi:lightbulb-on-outline";
        };
      }) simRooms;

      input_select = lib.optionalAttrs simulate {
        lighting_simulation = {
          name = "Simulate presence";
          icon = "mdi:home-account";
          options = [
            "auto"
            "on"
            "off"
          ];
          initial = "auto";
        };
      };

      template = [
        {
          binary_sensor = [
            (dark cfg)
          ]
          ++ lib.mapAttrsToList (k: rc: active k rc) approachKeys
          ++ lib.mapAttrsToList (k: rc: near k rc) (lib.filterAttrs (_: rc: hasNear rc) approachKeys)
          ++ lib.optionals simulate (
            lib.optional (presenceSensors cfg != [ ]) (idle cfg)
            ++ lib.optional (cfg.simulate.people != [ ]) (away cfg.simulate)
            ++ [ (simulating cfg) ]
          );
        }
      ];

      automation =
        lib.concatLists (
          lib.mapAttrsToList (k: rc: [
            (duskOn cfg k rc)
            (duskOff cfg k rc)
          ]) cfg.duskRoutines
        )
        ++ lib.concatLists (
          lib.mapAttrsToList (k: rc: [
            (roomOn cfg k rc)
            (roomOff cfg k rc)
          ]) cfg.rooms
        )
        ++ lib.concatLists (
          lib.mapAttrsToList (
            k: rc:
            lib.optionals (rc.approach != [ ] && rc.right != [ ]) [
              (approachRightOn cfg k rc)
            ]
            ++ lib.optionals (rc.presence != [ ] && rc.left != [ ]) [
              (approachLeftOn cfg k rc)
            ]
            ++ lib.optionals (hasNear rc && (rc.right != [ ] || rc.left != [ ])) [
              (approachNearOn cfg k rc)
            ]
            ++
              lib.optionals
                ((rc.approach != [ ] || rc.presence != [ ] || hasNear rc) && (rc.right != [ ] || rc.left != [ ]))
                [
                  (approachOff cfg k rc)
                ]
          ) cfg.approach
        )
        ++ lib.concatLists (
          lib.mapAttrsToList (k: rc: [
            (simRun cfg k rc)
            (simStop cfg k rc)
          ]) simRooms
        )
        ++ lib.optional (simulate && watchManual cfg) (simManual cfg);
    };
in
{
  inherit slug act mkLighting;
}
