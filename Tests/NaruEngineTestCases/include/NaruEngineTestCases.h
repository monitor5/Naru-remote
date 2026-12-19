/* C/ObjC unit tests of the NaruEngine facade. Each returns its failure count and stores the number
 * of checks it ran; Tests/NaruEngineTests wraps each one in an XCTest. */
#ifndef NARU_RDP_TEST_CASES_H
#define NARU_RDP_TEST_CASES_H

int naru_test_input_ring(int* out_checks);   /* naru_input.c: ring eviction, held-key release */
int naru_test_held_input(int* out_checks);  /* naru_input_api.c: held input carried to a new session */
int naru_test_monitors(int* out_checks);     /* naru_monitors.c: validate / fit / evaluate */
int naru_test_clip_convert(int* out_checks); /* naru_clip_convert.c + naru_clip_image.m */
int naru_test_reconnect_policy(int* out_checks); /* naru_reconnect_policy.c: storm guard */
int naru_test_liveness_verdict(int* out_checks); /* naru_liveness_verdict.c: liveness decision */

#endif
