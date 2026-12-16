package nl.niek.doorbellcompanion

import org.junit.Assert.assertEquals
import org.junit.Test

class CallActionTest {
    @Test
    fun sharedScriptReceivesTheDoorbellOfEachCall() {
        val script = ActionInfo("script.play_message", "Play message")
        assertEquals("script" to "turn_on", HomeAssistantAuth.serviceFor(script))
        for ((camera, name) in listOf("camera.front" to "Front", "camera.back" to "Back")) {
            val source = ActionSource(camera, name)
            val variables = mapOf("camera_entity_id" to camera, "doorbell_name" to name)
            assertEquals(mapOf("entity_id" to script.entityId, "variables" to variables), source.serviceData(script))
        }
    }

    @Test
    fun automationActionTogglesEnabledState() {
        val action = ActionInfo("automation.porch_lights", "Porch lights")
        assertEquals("automation" to "toggle", HomeAssistantAuth.serviceFor(action))
        val source = ActionSource("camera.front", "Front")
        assertEquals(mapOf("entity_id" to action.entityId), source.serviceData(action))
    }
}
