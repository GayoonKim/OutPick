# OutPick iOS 계약

## 원문과 변경 범위

앱과 서버가 공유하는 열거 값, 상태 전이, 식별자와 API 계약은 버전이 명시된 JSON에서 확인한다. [클라이언트 manifest](client-manifest.json)에 원본 저장소와 iOS에서 사용하는 사본의 경로, 해시가 있다. [브랜드 공개 계약](brand-operations/public-consumer-manifest.json)도 함께 확인한다.

채팅 검색의 [공통 자료](chat-search/README.md)는 Backend에서 관리하는 고정 사본이다. 앱의 소비 범위는 현재 코드와 테스트에서 확인한다. 계약을 바꿀 때는 소유 저장소에서 원문을 갱신하고 iOS 사본과 해시를 대조한다.

## 변경 원칙

- 호환되는 필드와 열거 값 추가도 계약 fixture와 각 소비자 테스트를 함께 갱신한다.
- 기존 의미를 바꾸거나 열거 값을 제거하면 `schemaVersion`을 올리고 이관과 원복 방법을 먼저 기록한다.
- 비밀값, 제공자 토큰, 이메일, 운영 인증정보와 실제 사용자 데이터는 계약 파일에 넣지 않는다.
- JSON 파싱과 소비자별 계약 테스트를 확인하고 [저장소 무결성 검사](../verification/repository-integrity.json)를 실행한다. 필수 검사가 통과하기 전에는 배포하지 않는다.
