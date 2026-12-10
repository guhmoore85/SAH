-- Replaces the deleted BigQuery scheduled query that built social_media.combined_metrics_full.
-- Unions Fivetran Facebook, Instagram and TikTok source tables into a single social metrics table.

{{ config(materialized='table') }}

with facebook as (
    -- Fivetran's posts_report has one row per post per day, each carrying the
    -- post's lifetime totals as of that day. Keep only the latest snapshot so
    -- Facebook is one row per post like Instagram/TikTok (otherwise ~96k rows
    -- for ~1.3k posts, and summed metrics are inflated). `date` is the post's
    -- created date, matching the other platforms and the DAYS_BACK windows.
    select
        cast(created_timestamp as date)                 as date,
        'Facebook'                                      as platform,
        'Post'                                          as content_type,
        page_name                                       as account_name,
        cast(page_id as string)                         as page_id,
        cast(post_id as string)                         as post_id,
        post_message                                    as content,
        post_url,
        cast(created_timestamp as date)                 as post_created_at,

        -- Engagement metrics
        cast(likes as int64)                            as likes,
        cast(clicks as int64)                           as clicks,
        cast(null as int64)                             as comments,
        cast(null as int64)                             as shares,
        cast(null as int64)                             as saves,
        cast(impressions as int64)                      as impressions,
        cast(null as int64)                             as reach,
        cast(media_views as int64)                      as media_views,
        cast(video_views as int64)                      as video_views,

        -- Video specific
        cast(video_avg_time_watched as float64)         as video_avg_time_watched,
        cast(video_view_time as float64)                as video_view_time,
        cast(video_views_10s as int64)                  as video_views_10s,
        cast(video_views_15s as int64)                  as video_views_15s,
        cast(null as float64)                           as video_completion_rate_pct,
        cast(null as float64)                           as video_midpoint_retention_pct,

        cast(is_most_recent_record as bool)             as is_most_recent_record,
        source_relation

    from {{ source('fivetran_facebook', 'facebook_pages__posts_report') }}
    where true  -- BigQuery requires a WHERE/GROUP BY/HAVING alongside QUALIFY
    qualify row_number() over (
        partition by page_id, post_id
        order by date_day desc
    ) = 1
),

instagram as (
    select
        cast(created_timestamp as date)                 as date,
        'Instagram'                                     as platform,
        case
            when media_type in ('VIDEO', 'REEL') then 'Video'
            when media_type = 'CAROUSEL_ALBUM' then 'Carousel'
            when media_type = 'IMAGE' then 'Image'
            else 'Unknown'
        end                                             as content_type,
        account_name,
        cast(user_id as string)                         as page_id,
        cast(post_id as string)                         as post_id,
        post_caption                                    as content,
        post_url,
        cast(created_timestamp as date)                 as post_created_at,

        -- Engagement metrics
        cast(like_count as int64)                       as likes,
        cast(null as int64)                             as clicks,
        cast(comment_count as int64)                    as comments,
        cast(null as int64)                             as shares,
        cast(null as int64)                             as saves,
        cast(coalesce(carousel_album_impressions, story_impressions, video_photo_impressions) as int64) as impressions,
        cast(reach as int64)                            as reach,
        cast(null as int64)                             as media_views,
        cast(coalesce(video_photo_views, reel_views, carousel_album_video_views) as int64) as video_views,

        -- Video specific
        cast(null as float64)                           as video_avg_time_watched,
        cast(null as float64)                           as video_view_time,
        cast(null as int64)                             as video_views_10s,
        cast(null as int64)                             as video_views_15s,
        cast(null as float64)                           as video_completion_rate_pct,
        cast(null as float64)                           as video_midpoint_retention_pct,

        cast(null as bool)                              as is_most_recent_record,
        source_relation

    -- Was sourced from Fivetran's own instagram_business__posts transformation,
    -- which is stuck ~5 months behind; stg_instagram_raw builds the same shape
    -- directly from the raw (and current) synced tables instead.
    from {{ ref('stg_instagram_raw') }}
),

tiktok_retention as (
    -- video_view_retention is TikTok's per-video retention curve: one row per
    -- point on the video's timeline (`second`) with the share of viewers still
    -- watching (`percentage`). TikTok's other percentage columns are fractions;
    -- the max() check keeps this right if the curve arrives as 0-100 instead.
    select
        video_id,
        second,
        percentage,
        max(percentage) over (partition by video_id)    as max_percentage
    from {{ source('tiktok_organic_app', 'video_view_retention') }}
    where coalesce(_fivetran_deleted, false) = false
),

tiktok_midpoint_retention as (
    -- % of viewers still watching at the halfway point: the last curve point
    -- at or before video_duration / 2
    select
        r.video_id,
        case
            when r.max_percentage > 1 then r.percentage
            else r.percentage * 100
        end                                             as midpoint_retention_pct
    from tiktok_retention as r
    inner join {{ source('tiktok_organic_app', 'video') }} as v
        on v.id = r.video_id
    where r.second <= v.video_duration / 2
    qualify row_number() over (
        partition by r.video_id
        order by r.second desc
    ) = 1
),

tiktok as (
    select
        cast(timestamp_seconds(create_time) as date)    as date,
        'TikTok'                                        as platform,
        'Video'                                         as content_type,
        regexp_extract(share_url, r'@([^/]+)/video')    as account_name,
        regexp_extract(share_url, r'@([^/]+)/video')    as page_id,
        cast(id as string)                              as post_id,
        caption                                         as content,
        share_url                                       as post_url,
        cast(timestamp_seconds(create_time) as date)    as post_created_at,

        -- Engagement metrics
        cast(likes as int64)                            as likes,
        cast(coalesce(website_clicks, 0) + coalesce(app_download_clicks, 0)
            + coalesce(email_clicks, 0) + coalesce(phone_number_clicks, 0)
            + coalesce(address_clicks, 0) as int64)     as clicks,
        cast(comments as int64)                         as comments,
        cast(shares as int64)                           as shares,
        cast(favorites as int64)                        as saves,
        cast(reach as int64)                            as impressions,
        cast(null as int64)                             as reach,
        cast(null as int64)                             as media_views,
        cast(video_views as int64)                      as video_views,

        -- Video specific
        cast(average_time_watched as float64)           as video_avg_time_watched,
        cast(total_time_watched as float64)             as video_view_time,
        cast(null as int64)                             as video_views_10s,
        cast(null as int64)                             as video_views_15s,
        -- full_video_watched_rate is a fraction (0.0024 = 0.24%)
        cast(full_video_watched_rate as float64) * 100  as video_completion_rate_pct,
        m.midpoint_retention_pct                        as video_midpoint_retention_pct,

        cast(null as bool)                              as is_most_recent_record,
        cast(null as string)                            as source_relation

    from {{ source('tiktok_organic_app', 'video') }}
    left join tiktok_midpoint_retention as m
        on m.video_id = id
    where coalesce(_fivetran_deleted, false) = false
),

unioned as (
    select * from facebook
    union all
    select * from instagram
    union all
    select * from tiktok
),

enriched as (
    select
        date,
        platform,
        content_type,
        account_name,
        page_id,
        post_id,
        content,
        post_url,
        post_created_at,

        -- Derived date parts
        extract(year from date)                         as year,
        extract(month from date)                        as month,
        format_date('%B', date)                         as month_name,

        -- Engagement metrics
        likes,
        clicks,
        comments,
        shares,
        saves,
        impressions,
        reach,
        media_views,
        video_views,

        -- Total engagement = all interactions summed
        coalesce(likes, 0) + coalesce(comments, 0) + coalesce(shares, 0)
            + coalesce(clicks, 0) + coalesce(saves, 0)
                                                        as total_engagement,

        -- Engagement rate = total engagement / impressions
        safe_divide(
            coalesce(likes, 0) + coalesce(comments, 0) + coalesce(shares, 0)
                + coalesce(clicks, 0) + coalesce(saves, 0),
            impressions
        )                                               as engagement_rate,

        -- Video specific
        video_avg_time_watched                          as avg_watch_time_seconds,
        video_completion_rate_pct                       as completion_rate_pct,
        video_midpoint_retention_pct                    as midpoint_retention_pct,

        -- Follower metrics (not available at post level from Fivetran)
        cast(null as int64)                             as new_followers,
        cast(null as int64)                             as total_followers,

        is_most_recent_record,
        source_relation

    from unioned
)

select * from enriched
