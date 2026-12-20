# Codex Master Implementation Prompt — Kindredly

Implement Kindredly as a complete native social networking and community application using the accompanying feature specifications as the product contract. The purpose is to create a functioning product that I can interact with, visually evaluate, shape and refine. Do not reduce it to a landing page, mockup, or disconnected collection of screens.

## Product architecture
Kindredly combines independent personal social networking, rich publishing and Discord-style communities. A user must be able to use personal profiles, friends, follows, Home, Explore, messaging and bookmarks without joining a community. Community membership, roles, channels and content audiences are separate from global social relationships. Share reusable content, identity, media and interaction infrastructure without conflating authorization scopes.

## Implementation environment
Inspect the existing Xcode project and preserve its bundle identifiers, signing configuration and existing assets. Use native SwiftUI for iOS and iPadOS, structured concurrency, typed models and feature-oriented modules. Use native navigation and system controls where appropriate. If no backend is established, adopt Supabase as the proposed backend (Postgres, Auth, Storage, Realtime), with migration files, row-level security and server functions for privileged operations. Never embed service-role credentials. Provide configuration instructions and a local preview/demo mode clearly distinguished from real connected functionality. Do not silently replace an existing backend. Voice and stage require an actual audio transport; use an adapter with documented provider configuration, not simulated audio presented as working.

## Navigation and design
Create Home, Explore, Communities, Messages and Profile primary destinations. Provide notifications, search, bookmarks and settings through clear contextual navigation. Use adaptive split views on iPad. Keep profiles consistently styled across the platform: controlled banners, avatars, badges and sections, not arbitrary individually redesigned or rainbow profiles. Establish reusable semantic design tokens, rich-content renderers, avatars, post cards, channel rows, message bubbles, sheets and accessible controls. Use SF Symbols for system interface iconography. Preserve native text selection, keyboard behavior and Dynamic Type.

## Functional implementation
Read every feature page in the archive. Implement every initial feature described there, including the full rich block editor, personal social graph, feeds, discovery, all channel types, direct and group messaging, community management, permissions, moderation, notifications, settings and persistence. Bots and integrations are explicitly future scope: reserve extension contracts but do not fabricate functioning bots. Implement a shared block document schema with stable block IDs, typed payloads, ordering, versioning, drafts and rendering across posts, resources and showcases. Support all listed text, expressive and media blocks. Provide actual interactions and persistent state rather than static samples.

## Data integrity and security
Create migrations for entities and relationships, foreign keys, uniqueness constraints, indexes, scoped access policies and transactional operations. Enforce audience visibility, membership and role permissions on every server read/write, including search, notifications and storage. Protect owner privileges and prevent role escalation. Handle blocks, mutes, deleted content, expired invites and concurrent updates. Use signed private media access, upload validation, pagination, rate limits and idempotent mutation identifiers. Store secrets in appropriate configuration, never in source. Implement account deletion and export workflows. Do not claim end-to-end encryption unless actually implemented.

## Delivery approach
Work through the entire specification in a coherent implementation pass, organizing dependencies internally: foundation and identity; social graph and content; messaging; communities and channels; moderation and settings; integration and polish. Do not stop after a scaffold or require me to manually assemble feature files. Connect every implemented surface to real navigation and its data layer. Where an external credential, entitlement or provider is required, implement the integration boundary and clearly identify the exact remaining configuration. Keep the project editable and avoid unnecessary abstraction or dependencies. Preserve user-created assets and existing functionality.

## Final handoff
Provide a concise implementation inventory mapped to the numbered feature pages, identify files and migrations created, list any external setup I must perform, and explicitly distinguish functioning features, demo-only behavior and unresolved integrations. Do not represent missing functionality as completed. The result should be a coherent app I can open and begin shaping visually.

DO NOT RUN BUILDS OR TESTS OR SIMULATORS ACTUALLY!!
