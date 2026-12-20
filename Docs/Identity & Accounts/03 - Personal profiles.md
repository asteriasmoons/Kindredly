# Personal profiles

**Feature 03 · Identity & Accounts**

## Purpose
Consistent profile layout with avatar, banner, bio, badges, counts and post tabs. This feature belongs to Kindredly’s independent personal social network.

## Experience and behavior
Allow controlled banner and profile-section personalization without custom layouts or rainbow themes. The entry point must be discoverable from the relevant profile, feed, conversation, community or settings surface rather than requiring users to navigate through unrelated features. Present the primary action prominently and put secondary actions in contextual menus. Preserve the user's navigation position after completing an action.

## Interface specification
Use native SwiftUI navigation, reusable Kindredly components and consistent typography, spacing and semantic colors. Show meaningful content first; use a detail view for expanded information and a sheet for focused creation or editing. Provide appropriate empty, loading, error and permission-denied states. Destructive actions require confirmation; reversible actions should update immediately and offer undo where practical.

## Data and implementation
Primary entities: **Profile, ProfileSection, Badge**. Give persistent entities stable identifiers, timestamps and ownership or scope where applicable. Define typed request/response models and repository methods for the actions described above. Persist authoritative state on the backend and cache permitted data locally. Apply access checks on the server, not only in the interface. Use pagination for unbounded collections and realtime updates only where useful.

## Rules and edge cases
Explicitly handle: Private profiles, blocked viewers, missing media. Never expose private content through search, notification previews, media URLs or stale cached data. Keep personal and community permissions distinct. Make asynchronous failures visible and preserve recoverable user input.

## Completion criteria
- The complete user journey described above is reachable through the actual app navigation.
- Authorized users can perform the specified actions and see persisted results after relaunch.
- The named edge cases have deliberate behavior rather than silent failure.
- UI supports accessible labels, Dynamic Type and appropriate iPad layouts.
- No decorative placeholder is presented as a functioning feature.
