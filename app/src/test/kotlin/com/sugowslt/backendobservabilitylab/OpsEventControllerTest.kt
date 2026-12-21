package com.sugowslt.backendobservabilitylab

import org.hamcrest.Matchers.containsString
import org.hamcrest.Matchers.not
import org.junit.jupiter.api.Test
import org.junit.jupiter.params.ParameterizedTest
import org.junit.jupiter.params.provider.ValueSource
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.http.MediaType
import org.springframework.test.web.servlet.MockMvc
import org.springframework.test.web.servlet.get
import org.springframework.test.web.servlet.post
import kotlin.test.assertEquals
import kotlin.test.assertNotEquals
import kotlin.test.assertTrue

@SpringBootTest
@AutoConfigureMockMvc
class OpsEventControllerTest {
    @Autowired
    private lateinit var mockMvc: MockMvc

    @ParameterizedTest
    @ValueSource(strings = ["", "{", """{"eventType":"invalid-secret"}""", """{"eventType":"x","payload":"invalid-secret","delayMs":"wrong"}"""])
    fun `invalid request bodies are client errors without echoing payloads`(body: String) {
        mockMvc.post("/api/v1/ops/events") {
            contentType = MediaType.APPLICATION_JSON
            content = body
            header("X-Trace-Id", "trace-bad-body")
        }.andExpect {
            status { isBadRequest() }
            header { string("X-Trace-Id", "trace-bad-body") }
            jsonPath("$.status") { value(400) }
            jsonPath("$.errorCode") { value("INVALID_REQUEST_BODY") }
            jsonPath("$.traceId") { value("trace-bad-body") }
            content { string(not(containsString("invalid-secret"))) }
        }
    }

    @Test
    fun `unsupported method and media type retain HTTP semantics`() {
        mockMvc.get("/api/v1/ops/events").andExpect {
            status { isMethodNotAllowed() }
            header { string("Allow", containsString("POST")) }
            jsonPath("$.status") { value(405) }
        }
        mockMvc.post("/api/v1/ops/events") {
            contentType = MediaType.TEXT_PLAIN
            content = "not json"
        }.andExpect {
            status { isUnsupportedMediaType() }
            jsonPath("$.status") { value(415) }
        }
    }

    @Test
    fun `malformed normal request increments the 400 counter not the 5xx counter`() {
        val before = normalCounts()
        mockMvc.post("/api/v1/ops/events") {
            contentType = MediaType.APPLICATION_JSON
            content = "{"
        }.andExpect { status { isBadRequest() } }
        val after = normalCounts()
        assertTrue(after.containsKey("400"))
        assertEquals(before.getOrDefault("400", 0.0) + 1, after["400"])
        assertEquals(before.filterKeys { it.startsWith("5") }, after.filterKeys { it.startsWith("5") })
    }

    private fun normalCounts(): Map<String, Double> {
        val response = mockMvc.get("/actuator/prometheus").andExpect { status { isOk() } }.andReturn().response
        return response.contentAsString.lineSequence()
            .filter { it.startsWith("http_server_requests_seconds_count{") }
            .filter { it.contains("uri=\"/api/v1/ops/events\"") && it.contains("traffic_type=\"normal\"") }
            .filter { it.contains("method=\"POST\"") }
            .groupBy { it.substringAfter("status=\"").substringBefore('"') }
            .mapValues { (_, samples) -> samples.sumOf { it.substringAfter("} ").toDouble() } }
    }

    @Test
    fun `publish 정상 요청시 accepted 응답`() {
        mockMvc.post("/api/v1/ops/events") {
            contentType = MediaType.APPLICATION_JSON
            content = """{"eventType":"test","payload":"{}","delayMs":0,"forceError":false}"""
            accept = MediaType.APPLICATION_JSON
            header("X-Trace-Id", "trace-test-1")
        }.andExpect {
            status { isOk() }
            content { contentType(MediaType.APPLICATION_JSON) }
            header { string("X-Trace-Id", "trace-test-1") }
            header { string("X-Traffic-Type", "normal") }
            jsonPath("$.status") { value("accepted") }
            jsonPath("$.traceId") { value("trace-test-1") }
        }
    }

    @Test
    fun `forceError 요청은 500 응답과 추적 ID를 반환한다`() {
        mockMvc.post("/api/v1/ops/events") {
            contentType = MediaType.APPLICATION_JSON
            content = """{"eventType":"test","payload":"{}","forceError":true}"""
            header("X-Trace-Id", "trace-error-1")
            header("X-Traffic-Type", "drill")
        }.andExpect {
            status { isInternalServerError() }
            header { string("X-Trace-Id", "trace-error-1") }
            header { string("X-Traffic-Type", "drill") }
            jsonPath("$.errorCode") { value("INTERNAL_SERVER_ERROR") }
            jsonPath("$.traceId") { value("trace-error-1") }
        }
    }

    @Test
    fun `검증 실패 요청은 400 응답을 반환한다`() {
        mockMvc.post("/api/v1/ops/events") {
            contentType = MediaType.APPLICATION_JSON
            content = """{"eventType":"","payload":"{}"}"""
            header("X-Trace-Id", "trace-validation-1")
        }.andExpect {
            status { isBadRequest() }
            jsonPath("$.errorCode") { value("VALIDATION_FAILED") }
            jsonPath("$.traceId") { value("trace-validation-1") }
        }
    }

    @Test
    fun `허용되지 않은 트래픽 유형은 normal로 정규화한다`() {
        mockMvc.post("/api/v1/ops/events") {
            contentType = MediaType.APPLICATION_JSON
            content = """{"eventType":"test","payload":"{}"}"""
            header("X-Traffic-Type", "customer-12345")
        }.andExpect {
            status { isOk() }
            header { string("X-Traffic-Type", "normal") }
        }
    }

    @Test
    fun `유효하지 않은 추적 ID는 안전한 값으로 교체한다`() {
        val result = mockMvc.post("/api/v1/ops/events") {
            contentType = MediaType.APPLICATION_JSON
            content = """{"eventType":"test","payload":"{}"}"""
            header("X-Trace-Id", "trace id with spaces")
        }.andExpect {
            status { isOk() }
            header { exists("X-Trace-Id") }
        }.andReturn()

        assertNotEquals("trace id with spaces", result.response.getHeader("X-Trace-Id"))
    }

    @Test
    fun `Prometheus에 요청 히스토그램과 제한된 트래픽 유형을 노출한다`() {
        mockMvc.post("/api/v1/ops/events") {
            contentType = MediaType.APPLICATION_JSON
            content = """{"eventType":"metrics-test","payload":"{}"}"""
            header("X-Traffic-Type", "unbounded-customer-id")
        }.andExpect {
            status { isOk() }
        }

        mockMvc.get("/actuator/prometheus").andExpect {
            status { isOk() }
            content { string(containsString("http_server_requests_seconds_bucket")) }
            content { string(containsString("traffic_type=\"normal\"")) }
            content { string(not(containsString("unbounded-customer-id"))) }
        }
    }
}
