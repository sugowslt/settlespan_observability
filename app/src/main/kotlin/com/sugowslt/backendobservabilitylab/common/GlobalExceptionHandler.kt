package com.sugowslt.backendobservabilitylab.common

import jakarta.servlet.http.HttpServletRequest
import org.slf4j.LoggerFactory
import org.slf4j.MDC
import org.springframework.http.HttpStatus
import org.springframework.http.converter.HttpMessageNotReadableException
import org.springframework.http.ResponseEntity
import org.springframework.web.ErrorResponse
import org.springframework.web.bind.MethodArgumentNotValidException
import org.springframework.web.bind.annotation.ExceptionHandler
import org.springframework.web.bind.annotation.RestControllerAdvice

@RestControllerAdvice
class GlobalExceptionHandler {

	private val logger = LoggerFactory.getLogger(GlobalExceptionHandler::class.java)

	@ExceptionHandler(MethodArgumentNotValidException::class)
	fun handleValidationException(
		exception: MethodArgumentNotValidException,
		request: HttpServletRequest,
	): ResponseEntity<ApiErrorResponse> {
		val traceId = MDC.get("traceId") ?: "unknown"
		val message = exception.bindingResult.fieldErrors.firstOrNull()?.defaultMessage
			?: "validation failed"
		val errorCode = "VALIDATION_FAILED"

		logger.error(
			"http.request.error errorCode={} status={} path={} traceId={} reason={}",
			errorCode,
			HttpStatus.BAD_REQUEST.value(),
			request.requestURI,
			traceId,
			message,
		)

		return ResponseEntity
			.status(HttpStatus.BAD_REQUEST)
			.body(
				ApiErrorResponse(
					status = HttpStatus.BAD_REQUEST.value(),
					errorCode = errorCode,
					message = message,
					path = request.requestURI,
					traceId = traceId,
				),
			)
	}

	@ExceptionHandler(Exception::class)
	fun handleGenericException(
		exception: Exception,
		request: HttpServletRequest,
	): ResponseEntity<ApiErrorResponse> {
		val traceId = MDC.get("traceId") ?: "unknown"
		if (exception is HttpMessageNotReadableException) {
			return ResponseEntity.badRequest().body(
				ApiErrorResponse(
					status = HttpStatus.BAD_REQUEST.value(),
					errorCode = "INVALID_REQUEST_BODY",
					message = "request body is missing or invalid",
					path = request.requestURI,
					traceId = traceId,
				),
			)
		}

		// Preserve Spring MVC's 4xx status and protocol headers (e.g. Allow for 405).
		// Reclassifying client errors as 500 also raises the monitored server error rate.
		if (exception is ErrorResponse && exception.statusCode.is4xxClientError) {
			val status = exception.statusCode
			return ResponseEntity.status(status).headers(exception.headers).body(
				ApiErrorResponse(
					status = status.value(),
					errorCode = HttpStatus.resolve(status.value())?.name ?: "CLIENT_ERROR",
					message = HttpStatus.resolve(status.value())?.reasonPhrase ?: "invalid request",
					path = request.requestURI,
					traceId = traceId,
				),
			)
		}

		val errorCode = "INTERNAL_SERVER_ERROR"

		logger.error(
			"http.request.error errorCode={} status={} path={} traceId={} reason={}",
			errorCode,
			HttpStatus.INTERNAL_SERVER_ERROR.value(),
			request.requestURI,
			traceId,
			exception.message,
			exception,
		)

		return ResponseEntity
			.status(HttpStatus.INTERNAL_SERVER_ERROR)
			.body(
				ApiErrorResponse(
					status = HttpStatus.INTERNAL_SERVER_ERROR.value(),
					errorCode = errorCode,
					message = "unexpected server error",
					path = request.requestURI,
					traceId = traceId,
				),
			)
	}
}
